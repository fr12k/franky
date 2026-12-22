# MCP OAuth 2.1 Authentication Flow — Blueprint

Blueprint for implementing OAuth 2.1 authorization-code + PKCE authentication
for OAuth-protected MCP servers in franky, based on the reference
implementation in mcpcheck (Go).

Source: `internal/mcpcheck/oauth.go`, `internal/mcpcheck/mcpcheck.go`,
`internal/sandbox/docker_mcpcheck.go`, `internal/sandbox/docker_create.go`,
`pkg/activities/mcp.go`. See also `docs/oauth-token-cache.md`.

## Big picture

Three actors:

1. **mcpcheck** (a short-lived check container or a local CLI run) runs the
   OAuth 2.1 authorization code flow with PKCE against the MCP server and
   persists the resulting token + client registration to a cache file.
2. **The worker** owns the cache directory (`<secretsDir>/mcp-oauth/`) and
   mounts it read-write into check containers, read-only (single file) into
   sandboxes.
3. **The sandbox** never runs OAuth. The MCP server definition is rewritten
   before mounting: the `oauth` block is replaced with
   `Authorization: Bearer ${MCP_OAUTH_TOKEN_<SERVER>}`, and the cached access
   token is mounted as a file and exported under that variable.

## Definition format

An MCP server definition opts into OAuth with an `oauth` block:

```json
{
  "mcpServers": {
    "atlassian": {
      "type": "http",
      "url": "https://mcp.atlassian.com/v2/mcp",
      "oauth": {
        "client_id": "...",
        "client_secret": "...",
        "client_id_metadata_document": "https://client.dev/...",
        "redirect_url": "http://127.0.0.1:PORT/callback",
        "scopes": ["..."],
        "callback_timeout_seconds": 120,
        "open_browser": true
      }
    }
  }
}
```

- `client_id` / `client_secret`: optional, `${VAR}` expanded.
- `client_id_metadata_document`: optional.
- `redirect_url`: optional.
- `scopes`: optional narrowing.
- `callback_timeout_seconds`: optional, default 120.
- `open_browser`: optional, local runs only.

An empty `"oauth": {}` means dynamic client registration (RFC 7591).

## The flow (mcpcheck)

Built on `github.com/modelcontextprotocol/go-sdk/auth` + `golang.org/x/oauth2`.
The SDK's `AuthorizationCodeHandler` drives discovery (protected-resource
metadata, authorization-server metadata), PKCE, state validation, and the code
exchange. mcpcheck supplies three hooks:

### 1. Redirect URL + loopback receiver (loopbackFetcher)

- If no `redirect_url` is configured: reserve a free loopback port
  (`net.Listen("tcp", "127.0.0.1:0")`), close it, and use
  `http://127.0.0.1:<port>/callback`. The receiver re-listens; a lost race
  fails loudly.
- The redirect URL must be `http` on a loopback host — enforced, because a
  non-loopback redirect is unreachable from the check container.
- A small `http.Server` serves the redirect path. On callback it extracts
  `code`, `state`, `iss` (or `error`) from the query and pushes them onto
  buffered channels; the user sees "Authorization received; you can close this
  window."
- The receiver lives until the check ends — the SDK may call fetch again after
  a failed attempt, so the redirect must keep being served.

### 2. AuthorizationCodeFetcher (fetch)

Called by the SDK with the authorization URL (it already contains PKCE
challenge and state):

- Record the URL in the report (`oauth.authorization_url`) — this is the
  production surface; the check container is headless.
- If `open_browser` is set, best-effort open the URL via the OS opener
  (`open` / `xdg-open` / `rundll32`), only for http(s) URLs, passed as a single
  exec argument (no shell).
- Wait (default 2 min, configurable) for the code channel, the error channel,
  or timeout; record the outcome in `oauth.state` ("authorized", "waiting for
  the user to authorize", "timed out ...").

### 3. Client registration (spec order)

1. `client_id_metadata_document` → `ClientIDMetadataDocumentConfig`.
2. Pre-registered `client_id`/`client_secret` (after `${VAR}` expansion).
3. The registration cached with a previous token (a dynamically registered
   client is reused — see below).
4. Dynamic client registration (RFC 7591) with metadata
   `{client_name: "ai-harness-mcpcheck", redirect_uris,
   grant_types: ["authorization_code"], response_types: ["code"]}`.

Other handler config: `RequestRefreshToken: true` (asks for `offline_access`
when offered — the token must outlive the container), and an optional
`ScopeFilter` when the definition narrows scopes.

### 4. Token wiring (the important part)

The transport calls `Authorize` on every 401 without trying the handler's token
source first. Two consequences the implementation is built around:

- **Proactive refresh.** A cached-but-expired token is refreshed before the
  first request: the cache's `initialSource()` builds an `oauth2.Config` from
  the cached registration (client id/secret, token URL, auth style, scopes) and
  returns `config.TokenSource(ctx, token)`, which is installed as
  `InitialTokenSource`. A lazy refresh would open the browser on every check.
- **Refresh-token rotation race.** A consent can still answer the same 401 the
  proactive refresh just renewed, arriving with the refresh token the refresh
  rotated away. On save (`NewTokenSource`), the cache's current refresh token
  wins over the consent's; a consent without a refresh token never erases one.

### 5. Token cache

- **Location:** `$MCP_TOKEN_DIR/<server>.json` when the env var is set; else
  the in-container default `/var/lib/mcpcheck/tokens/<server>.json` when that
  directory exists (the worker's read-write mount); else the local user cache
  dir `~/.cache/ai-harness-mcpcheck/tokens/`. `<server>` is the definition
  file name without `.json`. No usable directory → cache off, token dies with
  the container (check still works).
- **Content (`cachedGrant`):** the `oauth2.Token` (access + refresh + expiry),
  the client registration (client id/secret, token endpoint URL, auth style)
  and the granted scopes. The registration rides along because a refresh token
  is only usable with the client it was issued to — caching the token without
  it would strand the refresh token for dynamically registered clients.
- **Writes:** JSON, mode 0600, atomic replace (temp file in the same directory
  + rename). The token is copied before storing — x/oauth2's refresher mutates
  the original in place.
- **Reads:** missing/corrupt file just means "no cache", fall back to
  authorizing.
- **Persistence wrapper:** every `TokenSource` returned to the SDK is wrapped
  in `persistingTokenSource`, so every token it produces (a refresh rotates the
  refresh token) is written back to disk.
- **Report:** `oauth.token_cache` is `reused` (valid cached token, no consent),
  `refreshed` (expired, silently renewed), `stored` (fresh authorization
  written), or empty.

## Distributing the token: worker side

### Check container (CheckMCP / mcpCheckHostConfig)

- Short-lived container, same image, `CapDrop: ALL`, 0.5 CPU / 128 Mi,
  command = `mcpcheck <definition paths...>`.
- Mounts `<secretsDir>/mcp-oauth` read-write at `/var/lib/mcpcheck/tokens` —
  only the check container may write, because a consent or refresh must persist
  the rotated refresh token. The container runs as `nobody`; the deployment
  must make the directory writable by it.
- Secrets are bind-mounted as read-only files, never env vars
  (`docker inspect` exposes `Env`).
- Stdout is read back via `ContainerLogs` + `stdcopy.StdCopy` (demultiplexing
  the 8-byte-frame stream format) and parsed as the JSON report.

### Sandbox creation (mcpTokenBinds, oauthDefinition)

- Each OAuth server's cache file is mounted read-only into the sandbox at
  `<ContainerSecretsDir>/MCP_OAUTH_TOKEN_<SERVER>` (i.e.
  `/etc/harness/secrets/MCP_OAUTH_TOKEN_<SERVER>`). A missing file is a warn,
  not an error — the rewritten definition fails loudly, like a missing secret.
- The definition mounted into the sandbox is rewritten (`oauthDefinition`):
  delete the `oauth` block, add
  `headers["Authorization"] = "Bearer ${MCP_OAUTH_TOKEN_<SERVER>}"`. Refuses to
  rewrite if `headers` exists but is not a map (silently dropping it would
  change the server's requests) — the original is mounted then.
- The runner's shell prelude exports the access token from the mounted file
  (currently via `jq`), the same path regular secrets take.
- The read/write split is deliberate: only the check container can rotate the
  shared cache; a sandbox runs model output and must not clobber it — and
  couldn't refresh anyway, since the rewritten definition has no `oauth` block.
  The token the sandbox sends is whatever the last check renewed.

## Re-implementation checklist

- [ ] MCP server definition gains an optional `oauth` block (client
      credentials / metadata document / dynamic registration, scopes, redirect
      override, consent timeout, open-browser flag).
- [ ] On 401 from the server, run OAuth 2.1 auth-code + PKCE with metadata
      discovery; serve a loopback redirect; surface the authorization URL in
      the check report (headless) and optionally open a browser (local).
- [ ] Cache `{token, registration, scopes}` per server in a JSON file, 0600,
      atomic rename; registration cached because refresh needs the issuing
      client.
- [ ] Refresh expired cached tokens proactively (before first request),
      because the transport calls `Authorize` on 401 without consulting the
      token source.
- [ ] On every save, keep the newest refresh token (merge, never erase with an
      older/empty one) — rotation race.
- [ ] Wrap every token source so every produced token is persisted.
- [ ] Only the consent-running environment mounts the cache read-write;
      consumers get a single file read-only and a rewritten definition with a
      bearer header — consumers never run OAuth themselves.
- [ ] Report the outcome: authorization URL, state, and cache action
      (reused/refreshed/stored). Never put the access token in the report.

## Caveats (PoC status)

- Tokens are stored unencrypted on disk. Before production: encrypt at rest
  (vault/sealed secrets/OS keyring) or move into the deployment's secret
  manager; tighten host directory permissions.
- The sandbox-side token read shells out to `jq` in the runner prelude.
