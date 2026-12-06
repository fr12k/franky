# zmc findings — franky

Static analysis of the franky Zig sources with [zmc](https://github.com/fr12k/zmc)
(comment-driven ownership/borrow analyzer), built from source at commit `main`
(release v0.8.1 ships no binaries).

```bash
find src -name '*.zig' | xargs zmc all
```

Scope: 595 `.zig` files under `src/`. `zmc all` runs five passes:
annotations, documentation check, data flow, borrow checker (pessimistic
default), and safety checks.

## Summary

| Pass | Findings |
|---|---|
| Annotations (`@move`/`@consumes`/`@borrows`/`@unsafe`) | 0 annotations in the codebase |
| Documentation check | 868 public declarations missing doc comments |
| Data flow | 17 unused-variable warnings (+4,030 informational def/use lines) |
| Borrow checker | **19 errors** |
| Safety checks (use-after-free, double-free) | **0 findings** |

## Borrow checker errors (19)

### Double-consume / use-after-move (9)

| Location | Finding |
|---|---|
| `src/coding/tools/edit.zig:207` | use of moved/consumed value `file` in call to `readPositionalAll()` |
| `src/coding/tools/edit.zig:208` | double-consume of `file` via `close()` (already consumed) |
| `src/coding/tools/edit.zig:211` | double-consume of `file` via `close()` (already consumed) |
| `src/coding/security/permissions.zig:1659` | double-consume of `ev` via `deinit()` (already consumed) |
| `src/ai/stream.zig:216` | double-consume of `ev` via `deinit()` (already consumed) |
| `src/ai/types.zig:114` | double-consume of `v` via `deinit()` (already consumed) |
| `src/ai/types.zig:115` | double-consume of `v` via `deinit()` (already consumed) |
| `src/ai/types.zig:116` | double-consume of `v` via `deinit()` (already consumed) |
| `src/ai/vendored/http_client.zig:236` | double-consume of `connection` via `destroy()` (already consumed) |

### Unconsumed `@move` value leaks at end of scope (10)

| Location | Value |
|---|---|
| `src/coding/rpc.zig:333` | `w` |
| `src/coding/compression.zig:475` | `stats` |
| `src/coding/modes/proxy.zig:7636` | `mock` (test) |
| `src/coding/tools/subagent.zig:2446` | `cancel` |
| `src/coding/tools/write.zig:234` | `cancel` |
| `src/coding/tools/edit.zig:1360` | `cancel` |
| `src/coding/tools/grep.zig:1359` | `cancel` |
| `src/coding/mcp/oauth.zig:1850` | `stub` (test) |
| `src/agent/proxy.zig:72` | `w` |
| `src/ai/providers/anthropic.zig:914` | `cancel` |

> Note: zmc's pessimistic mode assumes every `var` is owned and every
> `deinit`/`close`/`destroy` consumes. The double-consume reports are
> mostly `defer x.close()` + explicit-`close()` patterns that are safe
> in Zig (idempotent or unreachable-after-early-return); the `cancel`
> "leaks" are cancellation tokens that are intentionally dropped.
> The safety pass (the high-signal one) reports **no** use-after-free
> or double-free.

## Data flow warnings (17 unused variables)

- `src/coding/tools/edit.zig` — `validSingleBinding` (:45), `validEditableBinding` (:46), `validateDynamicString` (:47)
- `src/coding/mod.zig` — `session_mod` (:26), `branching_mod` (:32), `slash_mod` (:36), `extensions_mod` (:37), `ext_catalog` (:38)
- `src/coding/config/profiles.zig` — `profiles_mod` (:28)
- `src/coding/config/settings.zig` — `env_overrides` (:292)
- `src/coding/mcp/oauth.zig` — `path_start` (:405)
- `src/ai/schema_sanitize.zig` — `gemini_unsupported_schema_keys` (:123), `sanitizeValue` (:128)
- misc — `at` (×2), `posix`, `Channel`

## Documentation check

868 public declarations without doc comments. Top offenders:

| File | Missing docs |
|---|---|
| `src/coding/mod.zig` | 73 |
| `src/sdk.zig` | 60 |
| `src/ai/vendored/http_client.zig` | 44 |
| `src/ai/types.zig` | 28 |
| `src/coding/session/mod.zig` | 27 |
| `src/ai/json_meta.zig` | 25 |
| `src/agent/types.zig` | 23 |
| `src/ai/mod.zig` | 22 |
| `src/coding/tools/subagent.zig` | 18 |
| `src/agent/agent.zig` | 18 |

## Annotations

No `@move` / `@consumes` / `@borrows` / `@unsafe` annotations exist in
the codebase, so zmc's strict tagged mode would be silent; the borrowck
results above come from the pessimistic default (every var owned).

---

Full raw output: 6,377 lines (`zmc all` over all `src/**/*.zig`).
