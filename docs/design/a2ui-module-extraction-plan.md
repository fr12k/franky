# A2UI module extraction plan

Status: **planned**. Extract the A2UI catalog, validator, renderer, and tests into a
standalone Zig package (`a2ui-zig`) hosted in its own repository. Franky depends on
it via `build.zig.zon`. The component library and playground live in the new repo.

## Motivation

A2UI is a pure data→UI pipeline: JSON component trees + a data model → validated
state + rendered DOM. Neither the validator nor the renderer needs an LLM, agent
loop, SSE, a transcript, or franky's session infrastructure. The LLM is one
possible *producer* of A2UI messages; rendering and validation don't care where
the messages come from. Bundling them inside franky couples UI iteration to
franky's full dependency tree and makes the renderer unusable outside franky.

## Module boundary

| Stays in `a2ui-zig` (new repo) | Stays in franky |
|---|---|
| Component catalog (`known_components`) | `Session` (state, SSE, replay ring, mutex) |
| `validateComponents` and all shape validators | `applyEnvelope` (calls module's validate) |
| `validBoundPointer`, `validEditableBinding`, `validSingleBinding` | Broadcast / action handling |
| `validateDynamicString`, `validateGraph` | HTTP endpoints (`/a2ui/events`, `/a2ui/action`) |
| `validateTableData`, `tableRowsAfterMerge`, `tableBinding` | Permission gate integration |
| `deepCopy`, `freeCopy`, `mergeJson`, `pointerAppendString` | `system_prompt_block`, tool description |
| All limits/constants (`max_components`, `max_dynamic_string`, …) | Chat panel host adapter (`a2ui.js`) |
| Renderer JS (`a2ui-renderer.js`) | Standalone demo host (`a2ui.html`) |
| Renderer CSS (`a2ui.css`) | Proxy asset routes |
| Presenter helper (`a2ui-presenter.js`) | |
| Renderer tests (`renderer.test.js`) | |
| Validation tests (Zig) | |
| Component library / playground (`examples/`) | |

## Public API of `a2ui-zig`

```zig
pub const known_components = [_][]const u8{ ... };

pub const Limits = struct {
    pub const max_components: usize = 512;
    pub const max_component_depth: usize = 32;
    pub const max_binding_path: usize = 512;
    pub const max_dynamic_string: usize = 16384;
    pub const max_badge_label: usize = 128;
    pub const max_alert_text: usize = 512;
    pub const max_table_text: usize = 512;
    pub const max_table_rows: usize = 100;
    pub const max_table_columns: usize = 12;
    pub const max_child_refs: usize = 512;
};

/// Validate a component batch. Returns an allocated error string on failure,
/// null on success. Caller frees the error string.
pub fn validateComponents(a: std.mem.Allocator, items: []const std.json.Value) !?[]u8;

/// Validate table data against existing + patched model.
pub fn validateTableData(a: std.mem.Allocator, items: []const std.json.Value, model: std.json.Value, patch: ?std.json.Value) !?[]u8;

/// Validate a graph (existing + incoming components) for cycles and depth.
pub fn validateGraph(a: std.mem.Allocator, existing: []const std.json.Value, incoming: []const std.json.Value) !?[]u8;

/// Deep-copy a JSON value (arena-independent).
pub fn deepCopy(a: std.mem.Allocator, v: std.json.Value) !std.json.Value;

/// Free a deep-copied JSON value.
pub fn freeCopy(a: std.mem.Allocator, v: std.json.Value) void;

/// Deep-merge src into dst (in place).
pub fn mergeJson(a: std.mem.Allocator, dst: *std.json.Value, src: std.json.Value) !void;

/// Append delta to the string at path in root (RFC 6901).
pub fn pointerAppendString(a: std.mem.Allocator, root: *std.json.Value, path: []const u8, delta: []const u8) !void;
```

## Repository structure

```
a2ui-zig/
├── build.zig              # exports `a2ui` module + `test` step
├── build.zig.zon          # package metadata, no deps (pure std)
├── src/
│   ├── catalog.zig        # known_components, validateComponents, shape validators
│   ├── validation.zig     # validBoundPointer, validEditableBinding, validSingleBinding, validateDynamicString
│   ├── graph.zig          # validateGraph, GraphNode, Graph
│   ├── table.zig          # validateTableData, tableRowsAfterMerge, tableBinding, validTableString
│   ├── json_util.zig      # deepCopy, freeCopy, mergeJson, pointerAppendString
│   └── limits.zig         # all max_* constants
├── renderer/
│   ├── a2ui-renderer.js   # shared component renderer
│   ├── a2ui.css           # shared styles
│   └── a2ui-presenter.js  # slide sync helper
├── test/
│   ├── validation.test.zig
│   └── renderer.test.js
└── examples/
    ├── gallery.html       # interactive component gallery
    └── playground.html    # live editor: paste JSON, see rendered output
```

## Franky integration after extraction

`build.zig.zon`:
```zig
.a2ui = .{
    .url = "https://github.com/franky-agent/a2ui-zig/archive/refs/tags/v0.1.0.tar.gz",
    .hash = "a2ui-0.0.1-...",
},
```

`build.zig`:
```zig
const a2ui_dep = b.dependency("a2ui", .{});
const a2ui_mod = a2ui_dep.module("a2ui");
franky_module.addImport("a2ui", a2ui_mod);
```

`src/coding/a2ui.zig` (franky side, shrunk):
```zig
const a2ui = @import("a2ui");
// Session, applyEnvelope, broadcast, action handling remain here.
// Calls a2ui.validateComponents / a2ui.validateTableData / a2ui.validateGraph
// instead of the local functions.
```

Renderer assets are `@embedFile`'d from the dependency:
```zig
const a2ui_renderer_js = @embedFile("../zig-pkg/a2ui-.../renderer/a2ui-renderer.js");
```

## Interface contract enforcement

Five layers guard against breaking changes when the module evolves independently:

1. **Pinned dependency** — franky's `build.zig.zon` pins a tarball hash, not a
   branch. Breaking changes are invisible until franky explicitly bumps the version.

2. **Franky's own tests are integration tests** — the test blocks in
   `src/coding/a2ui.zig` call `validateComponents`, `validateTableData`,
   `validateGraph`, etc. When franky imports the module, those same tests run
   against the module's code. If the API breaks, franky's `zig build test` fails.

3. **Contract tests in the module** (`test/contract.test.zig`) — assert the
   public API exists and behaves as documented: `known_components` is
   non-empty and contains all 16 expected names; `validateComponents`,
   `validateTableData`, `validateGraph` are callable with the documented
   `(result_alloc, scratch, items)` signature; `deepCopy`/`freeCopy` round-trip;
   `mergeJson` deep-merges; `pointerAppendString` creates and appends;
   `validBoundPointer`/`validEditableBinding`/`validSingleBinding` behave
   per contract; `validateDynamicString` enforces the 16KB limit.

4. **Renderer contract tests** (`test/renderer-contract.test.js`) — assert
   `createA2uiRenderer` returns an object with all expected methods
   (`renderTree`, `updateDataModel`, `appendDataModel`, `pointerGet`,
   `pointerSet`, `resolveDynamic`, `resolveContext`, `deepMerge`);
   `renderTree` produces DOM from a minimal tree; `onLocalChange` fires;
   renderer is stateless across instances; empty component lists are safe.

5. **Semver + changelog** — breaking API changes require a version bump.
   The `known_components` list, function signatures, and renderer return
   shape are the public contract. Internal functions (shape validators,
   `validationError`) are not part of the contract.

## Current status

- **Done**: a2ui module extracted, published as v0.0.0, wired as franky dependency
- **Done**: ~745 lines of duplicated validation code removed from `a2ui.zig` (30% reduction)
- **Done**: local `lib/a2ui/` removed (module is now external)
- **Done**: compatibility tests verify module and local copies agree
- **PR pending**: [fr12k/franky-a2ui#1](https://github.com/fr12k/franky-a2ui/pull/1) adds `assets.zig` for embedded renderer files
- **Next**: After PR merge + new release, replace `@embedFile` paths in `proxy.zig` to use `a2ui_mod.assets.renderer_js` etc., then remove `src/coding/modes/web/a2ui-renderer.js`, `a2ui.css`, `a2ui-presenter.js`
- **Stays in franky**: `src/coding/modes/web/a2ui.html` (host adapter), `src/coding/modes/web/a2ui.js` (chat panel adapter), `test/web/a2ui-renderer.test.js` (integration test)

## Extraction steps

1. Create the `a2ui-zig` repository with `build.zig`, `build.zig.zon`, and the
   module structure above.
2. Move the validation, graph, table, and JSON utility functions from
   `a2ui.zig` into the new module's source files. Make them `pub`.
3. Move the renderer JS, CSS, and presenter helper into `renderer/`.
4. Move the renderer tests into `test/renderer.test.js` (already standalone).
5. Extract the Zig validation test blocks into `test/validation.test.zig`,
   calling the module's public API directly.
6. Create `examples/gallery.html` — a static page that imports the renderer and
   renders each catalog component with sample data.
7. In franky, add the `a2ui` dependency to `build.zig.zon`, import the module,
   and replace the local validation functions with calls to the module.
8. Remove the extracted code from franky's `a2ui.zig` (it shrinks to Session +
   integration).
9. Verify `zig build test` passes in both repos.

## Component library (`examples/`)

The gallery page is a static HTML file that:
- Loads `a2ui-renderer.js` and `a2ui.css` from `../renderer/`
- Defines a sample data model and component tree for each catalog component
- Renders them all into a scrollable page with headings
- Includes a "Playground" section where a textarea accepts JSON and renders it
  live (no server needed — purely client-side)

This lets developers and designers iterate on components without running franky.

## Non-goals

- Do not move `Session`, `applyEnvelope`, SSE, action handling, or the system
  prompt out of franky. Those are integration code.
- Do not move the host adapters (`a2ui.js`, `a2ui.html`) out of franky. They
  are franky-specific glue.
- Do not add new components during the extraction. The catalog stays as-is;
  expansion happens after the split is stable.
