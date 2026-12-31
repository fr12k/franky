# franky vs. draft-ietf-wimse-aims-00 (AI Agent Identity Management System)

Assessment of the franky codebase (`main` @ `4415446`) against
`draft-ietf-wimse-aims-00` (WIMSE working group, Informational,
published 2026-09-15). AIMS is a consolidation/profile document: it
does not define new protocols but prescribes how to apply WIMSE,
SPIFFE, and the OAuth 2.0 family to AI-agent authentication and
authorization.

Relevant franky surface:

- `src/coding/mcp/oauth.zig` — MCP OAuth 2.1 client (discovery, PKCE
  consent, dynamic registration, token cache, refresh).
- `src/coding/mcp/client.zig` — bearer attachment, 401 → refresh →
  retry (`OAuthSession`).
- `src/coding/security/auth.zig` — provider credential loader
  (`auth.json`; externally-minted bearer records).
- `src/coding/mcp/config.zig` — static header auth
  (`"Authorization": "Bearer ${API_KEY}"`).
- `README.md` §"OAuth 2.1 (PKCE) for protected MCP servers".

## Conformance

| AIMS § | Requirement | franky status |
|---|---|---|
| §7 | Credentials short-lived; explicit expiry | Grant expiry with 30 s skew; proactive refresh; 401 → refresh-once-under-mutex → retry (`client.zig` `OAuthSession`). **Conforms.** |
| §7 | No static, long-lived client secrets for client authentication | Dynamic registration uses `token_endpoint_auth_method: "none"` (public client + PKCE, `oauth.zig` `registerClient`). Configuring a static `client_secret` now logs a warning. **Conforms (default path).** |
| §10.4.1 | User delegation via Authorization Code Grant + PKCE | Auth-code + mandatory PKCE S256 (rejected when AS doesn't advertise it); state validated in constant time; loopback redirects restricted to http-on-loopback; external callback broker validates state. **Conforms** — this is the flow AIMS prescribes. |
| §10.4.1 | Phishing-resistant user authentication (passkeys etc.) | Delegated to the user's authorization server/browser; nothing in franky blocks it. **Conforms by neutrality.** |
| §10.3 | Audience restriction | RFC 8707 `resource=<server URL>` sent on authorize and token exchange (tested). **Conforms** — ahead of the draft, which never mentions RFC 8707. |
| §10.9 | Least scope; token hygiene; no full-token logging | `scopes` config-narrowable; only `offline_access` auto-added when advertised; tokens never enter logs/env/reports; only the consent URL (PKCE challenge + state) is surfaced. **Conforms.** |
| §10.10.1 | Authorization-server capability discovery | RFC 8414 metadata with exact issuer validation (`validateMetadataIssuer`), plus RFC 9728 protected-resource metadata chaining. **Conforms.** |
| §10.10.2 | Protected-resource capability discovery | RFC 9728 discovery selects issuer/AS at runtime. **Conforms.** |
| §10.10.3 | Client capability discovery | `client_id_metadata_document` config field used as URL-valued `client_id` (self-hosted; document fetch/validation by relying parties not implemented — AIMS says "MAY"). **Partial.** |
| §8 / §15 | LLM MUST NOT have access to agent credentials | Bearer attached only by the transport layer; tokens never in logs; sandbox pattern (teller/sbx, `SANDBOX.md`) keeps provider keys out of env/disk. **Conforms**, with a caveat: MCP tool *results* enter the LLM context, so a malicious/compromised MCP server could attempt indirect identity disclosure (echoing request context, or logging the bearer on arrival). Server-trust limitation, not a franky defect. |
| §10.7 | Human in the loop | franky's consent is the authorization grant itself (auth-code flow), so user confirmation and authorization are not conflated. No CIBA-style mid-execution step-up exists; if mid-task approval prompts ever gate *new* scopes, they would need to bind to an AS-issued grant per §10.7. **Conforms for current design.** |
| §10.5 / §10.8 | Transaction tokens; no access-token forwarding between microservices | franky does not forward access tokens internally, so the §10.8 antipattern is absent. Relevant only if agent→agent (A2A) chaining is added. **N/A.** |

## Gaps

1. **§6/§7/§8 — WIMSE/SPIFFE workload identity: absent.** No SPIFFE
   ID, WIT, WPT, X.509-SVID, or mTLS anywhere. franky's agent identity
   toward MCP servers is (a) a dynamically registered OAuth
   `client_id`, (b) optional static `Bearer ${API_KEY}` headers,
   (c) `auth.json` records for LLM providers. AIMS §6 says agents
   MUST be uniquely identified by a WIMSE identifier with a
   cryptographically bound credential (§7). Expected gap: the
   normative references (`draft-ietf-oauth-spiffe-client-auth`,
   `draft-ietf-wimse-wpt`, `draft-ietf-wimse-identifier`) are still
   drafts. Likely next step: RFC 8705 mTLS client auth for the HTTP
   MCP transport, then `draft-ietf-oauth-spiffe-client-auth` when
   adopted.
2. **§10.4.2 — Agent-obtains-own-authorization: not implemented.**
   No Client Credentials Grant or JWT Authorization Grant (RFC 7523)
   path; headless/proxy mode depends on a pre-existing cached grant,
   and a dead refresh token ends in `OAuthConsentTimeout` (exit 1)
   with no machine-to-machine recovery. A §10.4.2 grant is the
   standards-aligned fix and the top follow-up.
3. **§7 — Static `client_secret` support remains** (pre-registered
   confidential clients). Now warned at authorize time; consider
   deprecating the field once ecosystem support for public clients is
   universal.
4. **§11 — Audit/observability: minimal.** Only cache-action and
   consent-URL log lines; no structured audit events per §11's
   minimum list (agent id, delegated subject, resource, decision,
   correlation id). §12/§13 place most of this on the deployment
   operator, but it becomes normative if franky ever acts as a
   policy-enforcing proxy.
5. **§10.10.3 — Client ID Metadata Document support is shallow**
   (URL as `client_id`; no metadata fetch/validation on the franky
   side). Acceptable per the draft's "MAY".

## Follow-ups (priority order)

1. Client Credentials Grant path (with pluggable client auth:
   `none`/private_key_jwt today, SPIFFE/mTLS when drafts land) for
   proxy/daemon mode — closes §10.4.2 and the headless
   `invalid_grant` dead-end.
2. ~~Warn on static `client_secret`~~ — done (2026, `oauth.zig`
   `authorize`).
3. ~~README standards-alignment note~~ — done (OAuth 2.1 section).
4. Track `draft-ietf-oauth-spiffe-client-auth` and RFC 8705 mTLS as
   the future replacement for `token_endpoint_auth_method: "none"`.
5. Re-assess when `draft-ietf-wimse-aims` advances, or when
   A2A/chaining support lands (then §10.5/§10.6/§10.8 apply).