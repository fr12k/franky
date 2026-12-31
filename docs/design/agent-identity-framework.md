# Franky vs. the AI Agent Identity Framework (Agent Passport / MCPS)

Gap analysis of the franky codebase against the AI Agent Identity
Framework specification: the four Agent Passport traits (identity &
ownership, scoped permissions, compliance stamps, revocation & receipts),
the MCP-vs-Passport division of labor, MCPS's four cryptographic
mechanisms, and the progressive trust levels L0–L4.

Sources consulted: the framework specification, the MCPS IETF
Internet-Draft (`draft-sharif-mcps-secure-mcp`), and franky's own code.

## 1. Franky's relevant architecture

Franky is both an **MCP client** (it connects to external MCP servers and
exposes their tools) and an **MCP gateway host** (its UDS bridge mediates
sandboxed model-written code → MCP servers). Relevant modules:

| Concern | Module | Notes |
|---|---|---|
| MCP client | `src/coding/mcp/client.zig` | `initialize` + `tools/list` discovery, JSON-RPC `tools/call`, `Mcp-Session-Id` handling, 401 → single OAuth refresh + retry |
| MCP config | `src/coding/mcp/config.zig` | Claude-Desktop-style `mcpServers` JSON; `${VAR}` env substitution in header values |
| OAuth 2.1 | `src/coding/mcp/oauth.zig` | Auth code + PKCE (S256 mandatory), dynamic client registration, refresh-token rotation with cross-process merge, on-disk token cache under `<secretsDir>/mcp-oauth/` (blueprint: `docs/design/mcp-oauth2-blueprint.md`) |
| Code-mode bridge | `src/coding/mcp_bridge.zig` | Per-session UDS server for sandboxed `code_exec` Python; per-session bearer token (constant-time compare), `SO_PEERCRED`/`LOCAL_PEERPID` verification, full permission-gate re-application per dispatch |
| Generated SDK | `src/coding/mcp_sdk.zig` | Deterministic typed Python stubs emitted from discovered `tools/list` schemas |
| Capability roles | `src/coding/security/role.zig` | `read` / `plan` / `code` / `full`; bound at session init; **no mid-session escalation** by design |
| Permissions | `src/coding/security/permissions.zig` | Persisted allow/deny/ask overlay, per-entry `revoke()`, bash-command fingerprinting, async prompt/resume gates |
| Auto-mode | `src/coding/security/auto_mode.zig` | Local rule classifier: auto-approves reversible calls, auto-denies irreversible / destructive / exfiltration-shaped ones; pure function layered under role gate + static overlay |
| Path/env safety | `src/coding/security/path_safety.zig`, `env_denylist.zig` | Canonicalization + root containment; secret-env denylist for spawned processes |
| Audit trail | `src/coding/session/persistence.zig`, `object_store.zig` | JSONL transcript; content blocks addressed by SHA-256 hashes; atomic appends; replay support |

## 2. Feature-by-feature assessment

### 2.1 Agent Passport traits

**Identity & Ownership — ❌ absent.**
Franky has no signed agent identity document. Nothing binds a session to
a verified organization, a human sponsor, or a deployment environment
(sandbox vs. production). The MCP client authenticates *to servers*
(API keys via `${VAR}` headers, OAuth 2.1 grants), but presents no
identity *about itself*. A remote MCP server sees an opaque OAuth client,
not "franky, owned by org X, running in sandbox Y under sponsor Z."

**Scoped Permissions & Limits — ✅ strong locally, not portable.**
This is franky's strongest axis, though it is enforcement rather than
delegation:

- Four-tier roles (`read`/`plan`/`code`/`full`) with fail-closed parsing
  (`error.UnknownRole` rather than silent fallback) and a deliberate
  no-escalation design.
- Allow/deny/ask overlay with tool-name globs and bash-command
  fingerprints; auto-mode `hardDeny` cannot be overridden by `allow`.
- Path containment (canonicalize + `startsInRoot`) and env denylists for
  spawned processes.
- OAuth tokens are short-lived with rotation — genuinely the
  "short-lived credentials rather than permanent API keys" model for
  OAuth-capable servers. Header-based `${API_KEY}` auth still relies on
  long-lived keys.

What is missing: none of these scopes are *exportable*. There is no token
or claim set a third-party MCP server could verify — the passport concept
requires scopes to travel with the agent, not stay in the client.

**Compliance & Risk Stamps — ❌ absent.**
No cryptographic signatures anywhere in the agent path; no attestation of
OWASP / NIST / EU AI Act checks. SHA-256 is used (session hashing, CCR
keys, PKCE digests), but only as checksums/derivations — no signing keys,
no verifiable stamps.

**Instant Revocation & Receipts — ⚠️ partial.**

- *Revocation:* `Store.revoke()` drops permission entries immediately and
  the bridge re-runs `permissions.Store.checkDetailed` on every dispatch,
  so a revoked tool is blocked in real time **within a session**. But
  there is no remote revocation channel — franky has neither issuer nor
  validator roles, so a distributed "revoke this agent" signal has
  nowhere to land.
- *Receipts:* the JSONL transcript plus the SHA-256 content-addressed
  object store gives a good local audit trail (every tool call, replayable
  via `session/replay.zig`). However it is **not tamper-evident**: appends
  are atomic but nothing chains or signs entries, so an attacker with
  filesystem access can rewrite history undetected.

### 2.2 MCP vs. Passport division of labor

Franky currently sits entirely on the "MCP = connectivity" side of the
framework's table. Interestingly, its `mcp_bridge.zig` is already a local,
single-host analogue of the passport-checking gateway: bearer token +
peer credentials + permission gate before any call leaves the sandbox.
That is the right *shape* for the framework's "gateway checks the agent's
passport before executing" model — it just authenticates a local process,
not an organizational identity.

### 2.3 MCPS's four mechanisms

| MCPS mechanism | Franky status |
|---|---|
| 1. Cryptographic Agent Passports (signed identity + server-side scope check) | ❌ No passport; equivalent scope checks exist but are local-only (`permissions.zig`) |
| 2. Per-message signing & non-repudiation (JCS canonicalization + ECDSA P-256, both directions) | ❌ No message signing; TLS only. Transcript logs exist but are unsigned |
| 3. Tool-definition integrity (rug-pull / tool-poisoning defense) | ❌ **Notable gap.** `client.zig` re-reads `tools/list` at startup and `mcp_sdk.zig` regenerates stubs, but there is no pinning or hashing of tool schemas across a session or between sessions. A malicious or compromised server can silently alter a tool's description/schema after approval and franky will adopt it. Persisting a hash of each approved tool object at discovery and re-verifying on reconnect would close this cheaply |
| 4. Replay & downgrade protection (nonce + 5-minute window + transcript binding) | ❌ No nonces, no envelope timestamps. Existing mitigations are adjacent: MCP session IDs, OAuth `state`, PKCE. JSON-RPC messages themselves are replayable if the transport is downgraded |

### 2.4 Progressive trust levels (L0–L4)

Franky's actual MCP posture maps to roughly:

| Level | Requirement | Franky today |
|---|---|---|
| L0 | Unverified plain MCP fallback | ✅ The default. Any `mcpServers` entry over HTTP with no verification |
| L1 | Self-signed passport + message signing | ❌ Closest analog: the UDS bridge's bearer token + peercred — self-authentication without signatures |
| L2 | Organization-verified passport | ❌ No issuer concept |
| L3 | Third-party attested passport + signed tools | ❌ |
| L4 | Full mutual authentication + live revocation | ⚠️ Partial: OAuth 2.1 gives server-authenticated channels with short-lived tokens, and local revocation is instant, but there is no mutual authentication and no revocation list |

In one line: franky is an **L0 MCP client with L1-style local process
authentication at the sandbox boundary**, plus a best-in-class local
permission engine (roles, auto-mode classifier, hard-deny, path/env
containment) that none of the passport platforms replicate — it is just
invisible to remote parties.

## 3. Summary scorecard

| Framework pillar | Verdict |
|---|---|
| Identity & ownership | Missing — no signed agent identity |
| Scoped permissions & limits | Strong locally (roles / overlay / auto-mode / PKCE); not exportable as credentials |
| Compliance & risk stamps | Missing — no signatures or attestations |
| Instant revocation | Good in-session (`revoke()` + gate re-check); no distributed revocation |
| Receipts | Good content (SHA-256-hashed JSONL transcript); not tamper-evident |
| Tool-definition integrity | Missing — no schema pinning; vulnerable to rug pulls |
| Replay protection | Missing at the message level (PKCE/state cover only the OAuth flow) |

## 4. Recommended roadmap (highest leverage first)

1. **Tool-definition pinning (cheap, high value).** Hash the full tool
   object (name + description + inputSchema) at discovery; persist
   approved hashes per server in the session store or a workspace trust
   file; on reconnect, fail closed (or prompt) on mismatch. Directly
   implements MCPS mechanism 3 with zero PKI.
2. **Tamper-evident receipts.** Add a rolling SHA-256 hash chain over
   transcript entries (`prev_hash` field per JSONL line) in
   `session/persistence.zig`. Audit-log integrity with no key management;
   sign the chain head only once identities exist.
3. **Agent identity document.** A `franky-passport.json` carrying agent
   name, org, sponsor, role ceiling, environment (sandbox/prod), and a
   permission-policy summary — self-signed at L1 with Ed25519 (already in
   `std.crypto`), presented to MCP servers that opt in. Structure it so
   an organizational CA can co-sign later (L2/L3).
4. **Per-message signing envelope.** JCS-style canonicalization +
   Ed25519/ECDSA signature + nonce + timestamp on `tools/call` for servers
   advertising MCPS support; negotiate the trust level during the
   `initialize` exchange (server capability hint → client picks L0–L4).
   The existing 401-refresh-retry path in `client.zig` is the natural
   insertion point for handshake negotiation.
5. **Export the permission engine as scopes.** Map role + overlay rules
   into a compact scope string inside the passport so remote gateways can
   pre-filter `tools/list` results — making franky's local policy
   machine-readable by third parties.

## 5. Bottom line

Franky's *local* security story (roles, layered permission gates,
sandboxed bridge, OAuth 2.1/PKCE, hashed transcripts) is already stronger
than what most Agent Passport platforms enforce on the client side. What
it lacks is any way to make that story **verifiable by others**: no signed
identity, no signed messages, no signed tool definitions, no tamper-proof
receipts. The roadmap above adds exactly those four primitives in order
of cost, moving franky from a plain-L0 MCP client toward the L2–L3 regime
the framework describes — without breaking compatibility with the
unverified servers that dominate today's ecosystem.