# Plan: address zmc findings

Companion to [`zmc-findings.md`](zmc-findings.md). Every zmc report was
manually verified against the source before writing this plan. Verdict:
**no true memory-safety bugs** — the safety pass is clean and all 19
borrowck errors are false positives of zmc's pessimistic ownership
model. The real, actionable findings are **11 genuinely dead
declarations** (~30 lines) found while verifying the dataflow warnings.

## 1. Verification results

### Borrow checker (19 errors) — all false positives, no code change

| Finding | Why it's a false positive |
|---|---|
| `tools/edit.zig:207/208/211` — use-after-move / double-`close()` of `file` | The `catch`-block `close()` calls are on mutually exclusive error paths; the final `file.close(io)` is the single live-path close. zmc can't model branch-exclusive consumes. |
| `security/permissions.zig:1659`, `ai/stream.zig:216` — double-`deinit()` of `ev` | Same pattern: `deinit` inside an early-`return` catch arm, then once on the success path. Mutually exclusive. |
| `ai/types.zig:114-116` — triple `v.deinit()` | `switch (self)` over a union — exactly one arm executes. zmc treats all arms as sequential. |
| `ai/vendored/http_client.zig:236` — double `connection.destroy()` | Two sequential loops over disjoint pool lists (`free` then `used`). |
| "unconsumed `@move`" ×10 (`cancel`, `w`, `stats`, `mock`, `stub`) | All are plain stack structs (a `Cancel` token, an `ArrayList` writer adapter, test doubles) that need no cleanup. zmc's pessimistic mode assumes every `var` is owned. |

**Action:** none. Do **not** "fix" these by restructured defers — the
current code is correct and idiomatic. If we ever adopt zmc in CI, run
it in `--tagged` mode (silent on untagged code) or gate only the
`safety` pass (which reported zero).

### Data flow (17 warnings) — 11 real dead declarations, 6 false positives

**True positives — dead code worth removing (verified by grep: zero uses):**

| Location | Item | Note |
|---|---|---|
| `src/coding/mod.zig:26,32,36,37,38` | `session_mod`, `branching_mod`, `slash_mod`, `extensions_mod`, `ext_catalog` aliases | zero uses; `pub const session`/`mcp`/etc. nearby provide the names |
| `src/coding/config.zig:28` | `profiles_mod` alias | only mentioned in a doc comment (line 14) |
| `src/coding/config.zig:292` | `env_overrides` table | **dead** — `applyEnvOverrides` manually inlines every env-var check; the comptime table is a stale leftover from before the "no inline for with runtime control flow" rewrite. The `EnvOverride` struct (line 283) becomes dead with it. |
| `src/coding/modes/worker.zig:14` | `at` alias | zero uses |
| `src/coding/session/create.zig:28` | `at` alias | zero uses |
| `src/coding/mcp_bridge.zig:26` | `posix` alias | zero uses |
| `src/ai/providers/google_vertex.zig:31` | `Channel` alias | zero uses |
| `src/coding/a2ui.zig:45-47` | `validSingleBinding`, `validEditableBinding`, `validateDynamicString` aliases | zero call sites anywhere in the file |
| `src/ai/providers/google_gemini.zig:123,128` | `gemini_unsupported_schema_keys`, `sanitizeValue` aliases | zero uses (the used alias is `appendSanitizedSchema`) |

**False positives (keep):**

| Location | Why |
|---|---|
| `src/coding/mcp/oauth.zig:405` `path_start` | used in the slice in the very next return expression; zmc's dataflow misses slice-index uses |
| `src/coding/modes/print.zig:26,32,36,37,38` | import aliases used only inside `test` blocks / later decls the dataflow pass didn't reach — needs a compile check before treating as removable, so classified keep |

(Note: the findings md attributed the `print.zig` five and the a2ui
trio to other files — the raw zmc output locates them as listed here.)

### Documentation check (868 missing doc comments)

Real but low value per line. Top offenders: `coding/mod.zig` (73),
`sdk.zig` (60), `vendored/http_client.zig` (44), `ai/types.zig` (28),
`session/mod.zig` (27), `ai/json_meta.zig` (25).

### Annotations / safety

0 annotations, 0 safety findings. Nothing to do.

## 2. Fix plan (ordered)

### Step 1 — delete the dead declarations  *(small, mechanical)*

Remove the verified-dead items listed above (`mod.zig` ×5,
`config.zig` ×2 incl. the now-unused `EnvOverride` struct, `worker.zig`,
`create.zig`, `mcp_bridge.zig`, `google_vertex.zig`, `a2ui.zig` ×3,
`google_gemini.zig` ×2 — 9 files, ~30 lines). For
`config.zig:292 env_overrides`, the doc comment on `applyEnvOverrides`
("Uses the comptime table above") goes stale — update it to describe
the manual per-var checks.

For `print.zig`'s five aliases: check each with `grep -c "<name>."`
against test blocks before touching; only remove if truly zero uses,
otherwise leave (they may exist for test convenience).

Verification: `zig build` + `zig build test` — dead-decl removal
cannot change behavior; compile success is sufficient proof.

### Step 2 — fix the findings doc's file attributions  *(docs)*

Amend `zmc-findings.md` so the dataflow table lists the correct files
(`a2ui.zig`, `modes/print.zig`, …) per the raw output, and mark each
item verified true/false positive.

### Step 3 — doc comments, opportunistically  *(no dedicated sprint)*

Do not batch-write 868 doc comments. Instead:

- Add doc comments to public decls in `sdk.zig` (60) and
  `coding/mod.zig` (73) — these are the two outward-facing API
  surfaces where docs have real consumer value.
- Skip `vendored/http_client.zig` (44) — vendored code; upstream
  churn makes local docs a merge burden.
- Everything else: leave to touch-as-you-go (add a doc comment
  whenever you modify a public decl).

### Step 4 — decide on zmc in CI  *(optional, later)*

If adopted: run only the `safety` pass (zero false positives observed,
catches real use-after-free/double-free) and/or `borrowck --tagged`.
The pessimistic default is unusable as a gate for this codebase.

## 3. Explicitly out of scope

- Restructuring `defer`/`close`/`deinit` patterns to appease
  pessimistic borrowck — would make correct code worse.
- Adding `@move`/`@consumes` annotations codebase-wide — large churn,
  no demonstrated bug to justify it.
- Doc-commenting all 868 declarations.
