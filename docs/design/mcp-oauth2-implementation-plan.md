# MCP OAuth 2.1 — franky Implementation Plan

How to implement the [mcp-oauth2 blueprint](mcp-oauth2-blueprint.md) in
franky's Zig MCP client. This document maps each blueprint concept to the
existing code and defines the concrete modules, types, and integration
points. Status: **in progress — M1 + M2 done, M3 partially done**.

Implementation status (updated as we go):

- **M1 — types + cache: DONE.** `src/coding/mcp/oauth.zig` (types, PKCE
  helpers, token cache with 0600 tempfile+fsync+rename, merge-on-save),
  `config.zig` parses the `"oauth"` block incl. empty-object = dynamic
  registration and `${VAR}` expansion of client credentials. Tests cover
  grant round-trip, skew expiry, origin/URL/percent helpers, PKCE RFC 7636
  test vector, cache save/load/drop, rotation-race merge, null-refresh
  preservation, corrupt-file handling.
- **M2 — discovery + refresh: DONE.** RFC 9728 + RFC 8414 discovery with
  fallback endpoint paths, `tryRefresh` (merge semantics, `invalid_grant`
  → drop cache), `OAuthSession` in `client.zig`, authorize-before-
  initialize in `discoverTools`, 401 → refresh-under-mutex → single retry
  in `callTool`. `discoverMcpTools` in `config.zig` resolves the cache dir
  (`FRANKY_MCP_TOKEN_DIR` → `FRANKY_HOME/mcp-oauth` → `~/.franky/mcp-oauth`)
  and threads `McpOptions`.
- **M3 — full consent flow: mostly DONE.** Loopback receiver (ephemeral
  127.0.0.1 bind or validated configured redirect), PKCE, RFC 7591 dynamic
  registration, OS browser opener (argv, no shell), code exchange, consent
  timeout. The `on_authorization_url` sink plumbing is in place; the
  per-mode sinks (proxy SSE event + web banner, rpc notification, stderr
  printer) are wired through `McpOptions` — currently all call sites pass
  the default (log) sink; the dedicated SSE/rpc events are TODO.
  End-to-end stub-AS test: TODO.
- **M4 — polish: TODO.** README + `--help` docs, `FRANKY_MCP_TOKEN_DIR`
  docs, optional `--mcp-oauth-login`, real-server validation.

Deviations from the original plan text below: the 401-retry lives in
`callTool` (not `callRemote`); `buildAuthorizationUrl` uses a `?`-then-`&`
query builder; `state` compare uses a local fixed-width constant-time
helper (`std.crypto.timing_safe.eql` is arrays-only in Zig 0.17);
`OAuthSession` carries `grant_arena` so refreshed grants can be duped
into the session arena.

## Existing assets (what we reuse)

| Blueprint concept | Existing franky code |
|---|---|
| `mcpServers` config parsing, `${VAR}` expansion | `src/coding/mcp/config.zig` — `parseConfigs`, `substituteEnv` (already strips CR/LF) |
| HTTP MCP transport, 401 detection | `src/coding/mcp/client.zig` — `callRemote` returns `error.Unauthorized` on 401/403 (lines 426, 543) |
| HTTP client w/ phase timeouts, proxy+TLS support | `src/ai/http.zig` — vendored `std.http.Client` (`Client`), `fetchAttemptPhased`, `Request{method,url,headers,body}` |
| TCP loopback listener | `std.Io.net.IpAddress.listen` — used in `modes/proxy.zig:177`, `modes/worker.zig:62`, `modes/print.zig:472` |
| `$FRANKY_HOME` / `$HOME/.franky` resolution | `src/coding/config.zig` — `loadAuthState` / `authJsonPathFrom` pattern; `src/coding/security/permissions.zig:941` |
| Atomic 0600 JSON writes | `src/coding/security/auth.zig` — `save()` (tempfile + fsync + rename, `Permissions.fromMode(0o600)`), plus mode-check on load (§H.1) — extract or mirror |
| Logging / reporting | `ai.log.log(...)` — structured, scope-tagged (`"mcp-client"`) |
| PKCE/crypto primitives | `std.crypto` (SHA-256 for `code_challenge`, `random.bytes` for verifier/state) + `std.base64.url_safe_no_pad` — both used elsewhere (update.zig sha256) |
| Session wiring | `discoverMcpTools` in `src/coding/config.zig:1914` — shared by print/proxy/rpc modes |

## What franky does NOT need from the blueprint

The blueprint's three-actor split (check container / worker / sandbox) is a
deployment concern of the ai-harness. franky is a single-user CLI: the
process that discovers MCP tools is the same one that later calls them. So:

- **No container mounts, no definition rewriting, no token hand-off.** The
  sandbox-side parts of the blueprint (`mcpTokenBinds`, `oauthDefinition`)
  are out of scope.
- What we take is the core: the OAuth 2.1 + PKCE flow, the on-disk token
  cache with client registration, proactive refresh, and the
  rotation-race-safe merge on save.
- The authorization URL is surfaced per-mode through an injected
  `on_authorization_url` callback (see §3.1):
  - **Interactive TUI**: print the URL to stderr and optionally open a
    browser (`open_browser` flag).
  - **Proxy mode (web browser UI)**: franky already runs an HTTP server with
    a browser UI, so the link is shown **clickable in the web UI** — broadcast
    as an SSE event to `/events` subscribers (new `oauth_authorization` event
    kind) and rendered as a prominent `<a target="_blank">` banner. The user
    clicks, consents in a new tab, and the loopback receiver completes the
    flow without the user leaving franky. **Loopback caveat:** the callback
    lands on `127.0.0.1` of the machine running the franky process — if the
    browser is on a different host than the proxy, the redirect is
    unreachable; that deployment must seed the cache out-of-band
    (e.g. `--mcp-oauth-login` on the proxy host). Same-host browser+proxy
    (the common dev setup) works end-to-end.
  - **Print / rpc (headless)**: print the URL to stderr (rpc: also emit it as
    a JSON-RPC notification so a driving client can display it); fail the
    server with a clear message if the consent times out.

## Target design

### New module: `src/coding/mcp/oauth.zig`

One file, ~700 lines, internally split into four sections:

```
src/coding/mcp/oauth.zig
├─ 1. Types (config + cache)
├─ 2. Discovery (RFC 9728 + RFC 8414)
├─ 3. Flow (PKCE auth-code: loopback receiver + consent + exchange)
└─ 4. Token cache (load/save/merge/refresh)
```

### 1. Types

```zig
/// Parsed from the "oauth" block of a server definition.
pub const OAuthConfig = struct {
    client_id: ?[]const u8 = null,          // ${VAR} already expanded
    client_secret: ?[]const u8 = null,
    client_id_metadata_document: ?[]const u8 = null,
    redirect_url: ?[]const u8 = null,
    scopes: []const []const u8 = &.{},      // narrowing; empty = server default
    callback_timeout_seconds: u32 = 120,
    open_browser: bool = false,
};

/// On-disk cache record (`cachedGrant` in the blueprint).
/// The registration rides along because a refresh token is only
/// usable with the client it was issued to.
pub const Grant = struct {
    access_token: []const u8,
    refresh_token: ?[]const u8 = null,
    /// Unix seconds; null = non-expiring.
    expires_at: ?i64 = null,
    scopes: []const []const u8 = &.{},
    // Client registration needed for refresh:
    client_id: []const u8,
    client_secret: ?[]const u8 = null,
    token_url: []const u8,
    /// Authorization-server issuer (for re-discovery avoidance).
    issuer: ?[]const u8 = null,
};

pub const CacheAction = enum { none, reused, refreshed, stored };
```

### 2. Discovery

Two GETs, in order, mirroring the go-sdk handler:

1. **Protected-resource metadata** (RFC 9728):
   `GET <resource-origin>/.well-known/oauth-protected-resource` →
   `authorization_servers[]`. Only needed when we don't already have a cached
   grant (its `token_url` short-circuits discovery).
2. **Authorization-server metadata** (RFC 8414):
   `GET <issuer>/.well-known/oauth-authorization-server` →
   `authorization_endpoint`, `token_endpoint`,
   `registration_endpoint` (optional), `code_challenge_methods_supported`
   (must include `S256`), `scopes_supported` (to decide whether to append
   `offline_access`).

Both fetches go through a thin `getJson(allocator, io, url, environ_map)`
helper built on `http_mod.fetchAttemptPhased` with a short timeout; no auth
headers. Discovery failures are non-fatal: missing AS metadata → fall back to
`<resource-origin>` as issuer with default endpoint paths, matching common
MCP server behavior.

### 3. Flow — `authorize()`

```zig
pub const AuthorizeOutcome = struct {
    grant: Grant,
    cache_action: CacheAction,
    authorization_url: ?[]const u8, // for reporting; never the token
};

pub fn authorize(
    arena: std.mem.Allocator,
    io: std.Io,
    server: *const config_mod.ServerConfig, // has .oauth != null
    environ_map: ?*const std.process.Environ.Map,
    cache_dir: ?[]const u8,   // null → cache off
    opts: AuthorizeOptions,
) !AuthorizeOutcome

pub const AuthorizeOptions = struct {
    /// true in the interactive TUI (enables OS browser opener);
    /// false in print/rpc/proxy contexts.
    interactive: bool = false,
    /// Called exactly once per consent attempt with the authorization
    /// URL (contains PKCE challenge + state — safe to display, NOT a
    /// credential). Each mode installs its own sink; must be
    /// thread-safe (proxy broadcasts under its events mutex).
    on_authorization_url: ?*const fn (
        userdata: ?*anyopaque,
        server_name: []const u8,
        url: []const u8,
        timeout_seconds: u32,
    ) void = null,
    userdata: ?*anyopaque = null,
};
```

Steps (checklist order):

1. **Cache load.** `cache_dir/<server-name>.json` → `Grant`. Missing/corrupt =
   "no cache", continue.
2. **Proactive refresh.** If cached grant is expired (or within a 30 s skew)
   and has a `refresh_token`: `POST token_url` with
   `grant_type=refresh_token` (+ client auth — secret in body, or Basic if we
   recorded that style). On success: **merge** (new refresh token wins; absent
   refresh token in response never erases the stored one), save, return
   `.refreshed`. On `invalid_grant`: drop the cache, fall through to consent.
   If the cached grant is still valid: return `.reused` — no network beyond
   discovery.
3. **Client registration** (spec order):
   `client_id_metadata_document` → pre-registered `client_id`/`secret` →
   cached registration (from the grant we just refreshed or discarded) →
   RFC 7591 dynamic registration: `POST registration_endpoint` with
   `{client_name: "franky", redirect_uris, grant_types: ["authorization_code"],
   response_types: ["code"], token_endpoint_auth_method}`.
4. **Loopback receiver.** If no configured `redirect_url`: bind
   `std.Io.net.IpAddress.listen` on `127.0.0.1:0`, read the assigned port,
   redirect = `http://127.0.0.1:<port>/callback`. Enforce loopback+http on a
   configured `redirect_url` (reject anything else — it would be unreachable).
   The listener is served on a spawned thread for the whole consent wait, so a
   retry after a failed attempt still works.
5. **PKCE.** `code_verifier` = 32 random bytes, base64url-no-pad (43 chars);
   `code_challenge` = base64url-no-pad(SHA-256(verifier)); `state` = 16 random
   bytes hex. Build the authorization URL:
   `authorization_endpoint?response_type=code&client_id=…&redirect_uri=…&state=…&code_challenge=…&code_challenge_method=S256[&scope=…][&resource=<server-url>]`.
   Scope = config `scopes` joined with spaces, plus `offline_access` when
   advertised in `scopes_supported` (blueprint's `RequestRefreshToken`).
   `resource` (RFC 8707) = the MCP server URL — several MCP authorization
   servers require it.
6. **Consent.** Invoke `opts.on_authorization_url` (every mode shows the
   link its own way — see §3.1); the TUI sink additionally prints
   `franky: authorize MCP server '<name>': <url>` to stderr. If
   `open_browser` and interactive and the URL is http(s), spawn the OS
   opener (`open`/`xdg-open`/`rundll32 url`) as a single argv element, no
   shell, best-effort. Wait up to `callback_timeout_seconds` (default 120)
   on the accept loop for `GET /callback?code=…&state=…[&iss=…]` or
   `?error=…`. Validate `state` (constant-time compare); validate `iss` when
   both sides provide one. Respond with a tiny HTML page: "Authorization
   received; you can close this window."
   Timeout → `error.OAuthConsentTimeout`; caller reports
   `state = "timed out waiting for the user to authorize"` and skips the
   server (does not abort the session).

### 3.1 Surfacing the authorization URL per mode

The OAuth wait is already fully asynchronous (accept loop on the loopback
listener with a timeout), so no mode needs to block its UI — the consent
happens in a *different* tab/window and the callback arrives on franky's own
listener.

| Mode | Sink implementation |
|---|---|
| Interactive TUI | Print URL to stderr (+ optional OS browser open). |
| **Proxy (browser UI)** | New `AgentEventKind.oauth_authorization` `{server_name, url, expires_in_s}` → `sse_mod.renderFrame` → `session.broadcastEvent`; the web UI renders a clickable banner (`<a href target="_blank" rel="noopener">Authorize ‹server›</a>`), `renderFrameHtml` emits the htmx variant. The link is *only* broadcast, never logged with tokens. Loopback caveat: works when browser and proxy share a host; remote-browser deployments seed the cache via `--mcp-oauth-login` on the proxy host. |
| Print | Print URL to stderr, keep waiting for the callback (the user may still complete consent in any browser on the same host). |
| rpc | Emit a JSON-RPC server→client notification `mcp/oauthAuthorization` `{server_name, url, expires_in_s}` so the driving client renders it however it wants. |

`AgentEventKind` gains the `oauth_authorization` variant (in
`src/agent/types.zig`) with matching `renderFrame`/`renderFrameHtml` arms in
`src/coding/sse.zig`; the proxy session's broadcast path
(`broadcastEvent`/`broadcastEventDual` in `src/coding/modes/proxy.zig:740`)
is reused unchanged — the OAuth module never touches session state directly,
it only calls the injected sink.
7. **Exchange.** `POST token_endpoint`, form body:
   `grant_type=authorization_code&code&redirect_uri&code_verifier&client_id
   [&client_secret]`. Parse `{access_token, refresh_token?, expires_in?,
   scope?}`. `expires_at = now + expires_in` (minus 30 s skew).
8. **Persist.** Save grant (`.stored`) with merge-on-save against whatever is
   on disk (another concurrent franky process may have refreshed meanwhile):
   the on-disk refresh token wins if ours is empty or older. See §4.

### 4. Token cache

- **Location** (first hit wins):
  1. `$FRANKY_MCP_TOKEN_DIR/<server>.json`
  2. `$FRANKY_HOME/mcp-oauth/<server>.json` (when `FRANKY_HOME` set)
  3. `$HOME/.franky/mcp-oauth/<server>.json`
  4. none resolvable → cache off; token lives for the session only
     (flow still works).
- **Format**: JSON serialization of `Grant`, written with the same
  tempfile+fsync+rename dance and `0o600` as `security/auth.zig:save`.
  Reject loading files more permissive than `0o600` on POSIX (same §H.1 rule).
- **Merge on save** (rotation race): read the current file, and if it holds a
  *different* refresh token than the one we started from, keep the file's
  refresh token but update the access token/expiry from our newer grant. A
  grant with `refresh_token == null` never erases a stored one.
- **In-session wrapping** (blueprint's `persistingTokenSource`): after any
  successful refresh during a tool call, immediately re-save through the same
  merge path.

### Integration into existing code

**`src/coding/mcp/config.zig`**
- `ServerConfig` gains `oauth: ?OAuthConfig = null`.
- `parseOneFile` parses the optional `"oauth"` object; `client_id` /
  `client_secret` go through the existing `substituteEnv`. Presence of
  `"oauth": {}` (empty object) is meaningful = dynamic registration — so
  parse presence, not non-emptiness.
- New helper `rewriteAsBearer(arena, server, token_env_name)` is **not**
  needed (no definition rewriting — see scope note). Instead the resolved
  access token is appended to `headers` at session setup.

**`src/coding/mcp/client.zig`**
- `McpToolCtx` gains `oauth_session: ?*OAuthSession` where

  ```zig
  pub const OAuthSession = struct {
      server_name: []const u8,
      cache_dir: ?[]const u8,
      grant: oauth.Grant,          // current in-memory token
      mutex: std.Io.Mutex,         // serializes refresh across tool calls
  };
  ```

- `discoverTools`: for servers with `oauth != null`, run
  `oauth.authorize(...)` **before** `initialize`; on success append
  `Authorization: Bearer <access_token>` to that server's headers and stash an
  `OAuthSession` in every `McpToolCtx` of that server. On
  `error.OAuthConsentTimeout` / auth failure: log warn + skip the server
  (same as other per-server failures today).
- `callRemote` / `callTool` 401 path: today `error.Unauthorized` just
  propagates. New behavior when `ctx.oauth_session != null`: refresh once
  under the session mutex (proactive-refresh path reused), persist via merge,
  retry the request **once** with the new token. Still 401 → propagate.
  This mirrors the blueprint's "transport calls Authorize on every 401".

**`src/coding/config.zig` — `discoverMcpTools`**
- Compute `cache_dir` once (env → FRANKY_HOME → HOME fallback) and pass it
  through to `client.discoverTools` (signature gains a small `McpOptions`
  struct carrying `cache_dir` + `AuthorizeOptions` — no new positional args).
- Each mode's call site installs the §3.1 sink: proxy wraps
  `session.broadcastEvent` (userdata = `*Session`), rpc wraps its
  notification writer, TUI/print install the stderr printer.

**CLI (`src/coding/config/cli.zig`)**
- No new flags required for the core flow. Optional later: `--mcp-oauth-login
  <server>` to run consent standalone (warms the cache without starting a
  session) — also the documented workaround for proxy deployments where the
  browser is not on the proxy host. Deferred, nice-to-have.
- Env var `FRANKY_MCP_TOKEN_DIR` documented next to `FRANKY_HOME`.

**Web UI (`src/coding/modes/proxy.zig` assets + `src/coding/sse.zig`)**
- `AgentEventKind.oauth_authorization` handled in the embedded JS: on
  receiving the event, show a dismissible banner with the clickable link and
  the timeout countdown; hide it when any subsequent event for that server
  arrives (success) or on an `agent_error` carrying the consent timeout.

### Security rules (carried from the blueprint + §H.1)

- Tokens/secrets never in env vars of spawned processes, never in logs or
  reports. Only the authorization URL is surfaced (stderr / SSE event /
  JSON-RPC notification) — it carries the PKCE *challenge* (not the
  verifier) and `state`, neither of which is a credential.
- Cache files `0o600`; refuse to read world/group-readable files (POSIX).
- Redirect URL must be `http` on a loopback host; enforced.
- `state` validated constant-time; PKCE `S256` mandatory.
- OS opener receives the URL as one argv element, no shell, http(s) only.
- Access token lives in memory (session arena) and in the 0600 cache file;
  the caveat from the blueprint stands: unencrypted at rest for now —
  document it in the same breath as `auth.json`.

### Testing plan

- `oauth.zig` unit tests with a loopback HTTP stub server (the
  `std.Io.net.IpAddress.listen` pattern used in existing tests):
  - metadata discovery parsing (both RFC documents),
  - PKCE challenge shape (S256 of verifier, base64url-no-pad),
  - full consent round-trip against the stub: authorize URL → synthetic
    callback → exchange → grant saved 0600,
  - refresh path: expired cache → refresh → merged save; `invalid_grant` →
    falls through to consent,
  - rotation race: stale grant saved after a concurrent refresh does not
    clobber the newer refresh token,
  - corrupt/missing cache file → treated as no cache.
- `config.zig` tests: `"oauth"` block parsing incl. empty object,
  `${VAR}` expansion of client credentials.
- `client.zig` tests: 401 → refresh → single retry → success; 401 with no
  session → unchanged `error.Unauthorized`.

### Milestones

1. **M1 — types + cache.** `OAuthConfig` parsing, `Grant`, cache
   load/save/merge + tests. No network.
2. **M2 — discovery + refresh.** Metadata fetch, proactive refresh, 401
   retry in `client.zig`. Lets existing cached tokens (hand-seeded) work.
3. **M3 — full consent flow.** Loopback receiver, PKCE, dynamic
   registration, browser open, exchange. End-to-end against a stub AS.
   Includes the §3.1 sinks: stderr printer, `oauth_authorization` SSE event
   + web-UI banner in proxy mode, rpc notification.
4. **M4 — polish.** Docs (README + `--help`), `FRANKY_MCP_TOKEN_DIR`
   docs, optional `--mcp-oauth-login` (also the remote-browser proxy
   workaround), real-server validation (e.g. Atlassian MCP).

### Size estimate (rough)

Calibrated against comparable franky modules (`security/auth.zig` = 605
lines incl. 11 tests; `mcp/client.zig` = 565; `mcp_bridge.zig` = 483;
`sse.zig` = 485). Lines are total file lines including doc comments and
tests; production-to-test ratio in this codebase is roughly 2:1.

| Component | New (LOC) | Modified (LOC) | Notes |
|---|---|---|---|
| `src/coding/mcp/oauth.zig` (new) | **~900–1,100** | — | Types ~100; token cache (load/save/merge, 0600, §H.1 check) ~200; discovery ~120; PKCE + URL build ~80; loopback receiver + consent wait ~200; exchange + dynamic registration ~150; stub-AS tests ~250–400. The big unknown is Zig 0.17 `std.Io` TCP-accept ergonomics — the receiver is the riskiest section. |
| `src/coding/mcp/config.zig` | ~80 | ~20 | `OAuthConfig` struct + `"oauth"` block parsing + tests. |
| `src/coding/mcp/client.zig` | ~120 | ~40 | `OAuthSession`, authorize-before-initialize in `discoverTools`, 401→refresh→single-retry in `callRemote`/`callTool`, tests. |
| `src/coding/config.zig` (wiring) | ~60 | ~20 | cache-dir resolution, `McpOptions`, sink plumbing in `discoverMcpTools`. |
| `src/agent/types.zig` + `src/coding/sse.zig` | ~70 | ~15 | `oauth_authorization` event kind + `renderFrame`/`renderFrameHtml` arms + tests. |
| Proxy web UI (embedded JS/HTML in `proxy.zig` assets) | ~80 | ~10 | Banner rendering, countdown, dismiss-on-success. |
| rpc notification (`src/coding/modes/rpc.zig`) | ~40 | ~10 | `mcp/oauthAuthorization` server→client notification. |
| CLI + docs (`cli.zig`, README) | ~50 | ~30 | `FRANKY_MCP_TOKEN_DIR` help text, README section, optional `--mcp-oauth-login` (~+80 if built). |
| **Total** | **~1,400–1,700 new** | **~150 modified** | across ~8 files. |

Per milestone: **M1 ≈ 350–450** (pure logic, no network — cheapest),
**M2 ≈ 300–350**, **M3 ≈ 550–650** (receiver + full flow + sinks — the
bulk), **M4 ≈ 100–200**. For comparison, the entire existing MCP client
feature (config + client + bridge + sdk glue) is ~1,300 lines, so OAuth
support roughly **doubles** the MCP subsystem. The estimate excludes any
sandbox/container distribution work (out of scope per above) and assumes
no external OAuth dependency is vendored — everything is hand-rolled on
`std.crypto` + the vendored HTTP client.

### Explicit non-goals (v1)

- Sandbox/container token distribution (blueprint's worker side).
- Encrypted-at-rest token storage (vault/keyring) — follow-up, shared with
  `auth.json` hardening.
- Client-credentials grant, device-code grant, token revocation endpoint.
- stdio-transport MCP servers (OAuth applies to HTTP transport only).
