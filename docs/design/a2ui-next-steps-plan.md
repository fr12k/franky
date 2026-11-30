# A2UI shared renderer — next implementation plan

Status: **implementation started**. Keep `/a2ui.html` and the existing chat panel as separate hosts, with one shared component renderer. Preserve each host’s layout, surface selection, and connection behavior. New catalog components, starting with `DataTable`, render in both hosts when they display the same surface. Node’s built-in test runner exercises the production shared renderer and shared host slide-sync helper with a lightweight DOM shim, including Badge/Progress live updates, DataTable semantics and empty states, RFC 6901 and @local bindings, form edits/actions, stale-button protection, slide index clamping/counter state, unknown components, and text-only rendering. `zig build test-web` runs these tests directly, and the default `zig build test` includes them. Shared A2UI styles now add visible keyboard focus and reduced-motion safeguards. Real-browser parity, screen-reader checks, and a complete accessibility pass remain outstanding.

## Current implementation

A2UI is an opt-in proxy feature (`--a2ui` / `tools.a2ui.enabled`) exposed to the model through `a2ui_render`. The tool accepts a `messages` array of A2UI envelopes; each message is validated, applied to session state, and broadcast to the renderer over `/a2ui/events` SSE. Validation failures are returned to the model, supporting a generate–validate–correct loop.

The Zig session layer currently has per-surface component/data-model state, create/delete surface handling, deep-merge data updates, appendDataModel, component upsert/removal host projection, serialized snapshots and a bounded SSE replay ring. HTTP action handling turns UI button events into agent-visible user messages, with special interception for permission decisions. The browser renderer is a bespoke vanilla-JS implementation and `/a2ui.html` remains a standalone demo/surface.

Supported catalog today: `Column`, `Row`, `Text`, `Button`, `TextField`, `CheckBox`, `Card`, `ToolCall`, `CodeBlock`, `Diff`, `ThinkingBlock`, `StreamingText`, `DataTable`, `Badge`, `Progress`, `Alert`. Data binding is string/JSON-pointer oriented (`@path`), input changes are local/two-way, and submitted context/actions cross back through buttons. The server validates IDs, references and required component fields. The tool description now advertises the full supported catalog and has a regression test against drift, though renderer schemas and server validation remain separately maintained. A2UI operations are explicitly a limited franky subset, not full external-client interoperability.

## A2UI v1.0 compatibility assessment (checked against the official spec)

**Scope statement:** Franky implements a useful A2UI-inspired subset with a bespoke renderer; it is **not currently an A2UI v1.0 interoperable renderer**. The quickstart is an SDK demo; the normative baseline is the v1.0 protocol/schema and catalog. Treat compatibility as a deliberate future goal, not something implied by shared message names. This assessment is a static source audit, not a claim of conformance testing against vendored official schemas (none are currently in the repo).

| Area | v1.0 expectation | Franky today | Status / consequence |
|---|---|---|---|
| Agent → renderer envelope | Standard v1.0 messages for create/update/delete and function RPC | Accepts createSurface, updateComponents, updateDataModel, deleteSurface, plus Franky appendDataModel. Rejects unknown/RPC forms. | **Partial/custom.** appendDataModel is Franky-only; callRendererFunction and agentFunctionResponse are unsupported. |
| Renderer → agent | Standard action/function responses with surface/component identity, timestamp, context and optional metadata | Browser POSTs action to `/a2ui/action`; server requires name/surfaceId/sourceComponentId and checks the current Button action name. It formats a Franky transcript user message; permission decisions are intercepted. | **Partial/custom.** HTTP is a valid transport choice, but this is not a general renderer_to_agent endpoint or function RPC. The guard is staleness protection, not authorization. |
| Surfaces | Catalog identity/metadata, supported catalogs and data-model delivery semantics | Server stores arbitrary surface IDs; hosts currently render only `main`. createSurface is idempotent registration and ignores catalogId/sendDataModel. | **Partial.** Server registry is multi-surface, but host selection and catalog negotiation are not. |
| Component updates/tree | Spec-defined component representation, catalog rules, structural validation and progressive updates | Franky adjacency list; updateComponents replaces the whole server surface list; host projections use separate upsert APIs. | **Unverified / partial.** Full replacement may be allowed; confirm against normative §updateComponents before treating it as a deviation. Do not assume schema-compatible data or progressive behavior matches SDKs. |
| Data model/bindings | RFC 6901 `@path`; spec-defined update operations and deletion/unset semantics; `@call` invokes a renderer function under RPC semantics | Deep-merge updateDataModel; validated `@path`; Franky-only client `@local`; `@call` rejected. | **Partial/custom/unverified.** `@local` is an extension. Verify unset/deletion behavior and update merge semantics against the exact normative schema. |
| Actions/functions | Spec action contract and bidirectional callRendererFunction/callAgentFunction response loop | Agent `action.event` posts to Franky; closed `action.local` setPath/increment mutates client-only `/local/` state. | **Partial/custom.** Local actions are bounded Franky primitives, not A2UI function RPC; function calls/responses are absent. |
| Catalog | Catalog IDs, catalog-defined component/function schemas and rules; mixing where supported | Closed Franky catalog maintained across Zig, prompt/tool descriptions, JS and CSS. No official catalog ID, schema artifact or compatibility mapping. | **Intentionally custom.** Matching names such as Text/Button do not establish wire/catalog compatibility; this is not inherently a defect unless official catalog compatibility is a goal. |
| Standard component fields | Schema-defined common properties, including `@catalogId`, `@accessibility`, `@metadata`, and `@checks` | Franky-specific props and limited validation; no general metadata/accessibility/check support or catalog mixing. | **Gap for interoperability.** Add schema-backed common-property handling before claiming conformance. |
| Error contract | Standard validation codes and JSON-pointer paths, including allowed-parent/child and operation feedback | Returns `{error:{code,surfaceId,path,message}}`, mainly `VALIDATION_FAILED` / `EXPRESSION_ERROR`; unknown components include a catalog hint. | **Partial.** Useful correction feedback exists, but the standard taxonomy and parent/child error contracts are absent. |
| Transport | Protocol is transport independent; SSE/HTTP bindings are valid choices | Opt-in HTTP endpoints and SSE with replay ring/snapshot recovery. | **Transport is a strength**, but transport compatibility alone does not imply protocol compatibility. |
| Accessibility/presentation | Catalog schemas and renderer expose accessibility semantics; host renders native UI | Semantic table and labeled controls, focus-visible styles, host fullscreen and slide-role conventions; no general `@accessibility`; real browser/screen-reader review remains. | **Partial.** Existing work is host/component-specific, not spec metadata support. |
| Client-only local state | Does not replace server data or standard function RPC | Franky `@local` model and `/local/` action paths are isolated from server updates and excluded from implicit event-context resolution. | **Intentional extension.** Useful for local navigation; never describe it as standard `@path` or function RPC. |

### Source-audit findings and items needing normative/schema confirmation

- Unsupported message/RPC forms: `callRendererFunction`, `callAgentFunction`, `rendererFunctionResponse`, and `agentFunctionResponse`, including response/error correlation and catalog-function dispatch.
- Surface/catalog negotiation: `@catalogId`, `sendDataModel`, supported-catalog discovery, and catalog mixing.
- Component common fields/semantics: `@catalogId`, `@accessibility`, `@metadata`, `@checks`, and schema-driven common-property validation.
- Catalog compatibility: official Basic Catalog schema/implementation guide is not vendored or used; the Franky catalog has no generated schema or allowed-parent/child rules.
- Error taxonomy: standard codes such as `UNALLOWED_PARENT` / `UNALLOWED_CHILD` and operation-specific feedback are not emitted; Franky uses its compact error format. Confirm exact required error coverage/semantics against the current v1.0 schema.
- Golden conformance suite: no pinned official-schema/golden corpus currently checks acceptance and serialized renderer-to-agent messages. This is a testing gap for interoperability claims, not evidence that all Franky behavior is invalid.

The implementation roadmap below closes Franky product gaps first while retaining an explicit “subset, not interoperable” boundary. Track spec conformance separately: do not expand the custom catalog to chase official catalog feature parity. If interoperability is approved, prioritize protocol/schema compatibility before catalog breadth.

## Proposed component roadmap

Start with renderer consolidation and Franky compatibility tests. Franky remains an explicit subset until a separate v1.0 conformance phase is approved; do not label the custom catalog interoperable.

### P0 — foundation before adding many components

- Keep the v1.0 compatibility matrix above as the scope source of truth: mark each item Supported / Partial / Unsupported / Intentionally custom, and update it when wire behavior changes.
- If external v1.0 interoperability is approved, create a separate conformance epic before implementation: pin official v1.0 schemas/catalog definitions; verify exact updateComponents replacement/merge and updateDataModel deletion semantics; adopt standard envelope/common-field names and error codes; add positive/negative schema fixtures plus renderer_to_agent/action round-trip tests; implement or explicitly exclude RPC/catalog negotiation. Do not mix Franky-only `@local`, `action.local`, or `appendDataModel` semantics into standard messages.
- Inspect the browser hosts and shared renderer before proposing presenter features. Confirm which component names, layout props, visibility behavior, local actions, fullscreen, images/dividers, and keyboard interactions are genuinely absent; keep the server catalog and renderer catalog in sync.
- For a presenter vertical slice, decide semantics before implementation: (1) selected-slide/visibility state, (2) constrained local action operations that cannot execute arbitrary code, (3) host-owned fullscreen and keyboard handling with focus/accessibility rules. Prefer a scoped `Tabs`/presentation primitive over general conditional templates unless a separate visibility contract is justified.
- Add shared golden fixtures for supported Franky components/envelopes and both hosts. Keep those distinct from official v1.0 conformance fixtures.
- Define a compact catalog reference (component props, types, binding semantics, examples) and use it to update server error messages/model instructions. The tool summary now advertises every supported type, and a unit test guards the list; a single schema source is still an open maintenance improvement.
- Add renderer tests for dynamic path resolution, input binding/action context, escaping, missing values, and unknown component behavior. **Shared-renderer unit coverage now includes** RFC 6901 resolution, bound TextField/CheckBox edits, explicit action-context resolution, current and stale button clicks, safe text rendering, missing/invalid-value fallbacks, prototype-like pointers, DataTable empty states, and unsupported components. Server-side pointer validation rejects prototype-chain paths, with validation regression cases.
- Specify limits: maximum component count/tree depth, text and code lengths, table row count, and action payload size. Fail with structured validation errors rather than browser hangs.
- Share component DOM rendering, bindings and action-context resolution first. Then consolidate tree traversal and reusable component styling where parity tests support it. Keep host-specific layout, surface selection and SSE lifecycle in the adapters.
- Test both hosts with the same wire fixtures, including local form submission and permission buttons. Validate cycles against the resulting graph and bound browser traversal as a backstop.

### P1 — presenter primitives (initial implementation slice)

Source review confirmed the reported gaps: the validator and renderer share a 15-component catalog, all reachable components previously rendered, `@call` is rejected, and neither host implements fullscreen or arrow/Escape handling. The initial presenter slice below is implemented in the server validator, shared renderer, model prompt, and tool summary. It deliberately avoids `Tabs`, arbitrary CSS/layout props, and executable function bindings.

- Current slice: optional literal boolean `visible` (`false` hides the component subtree; absent/true shows it) and renderer-local button operations `setPath` and `increment`. Local writes now target a distinct client-only local model rather than the server-provided surface data model. General properties explicitly bind with `@path` (server model) or `@local` (client-only model); there is no implicit cross-source fallback.
- Local-only buttons use a separate `action.local` object, not `action.event.local`; local controls never POST and do not send an agent turn. Keep the action exactly one of a normal `action.event` or local `action.local` operation. The operation and its fields remain closed allowlists, never a function name or expression. Local operations write only within client-owned `/local/...` state, never updateDataModel or SSE. `@local` is not resolved when building event context, so it is not implicitly submitted to the agent.
- General dynamic props are now supported for text and visibility using explicit `{"@path":"/x"}` server bindings or `{"@local":"/local/x"}` client-only bindings. Extend these bindings consistently to remaining eligible props after reviewing their types and fallback behavior. Previous/Next can change `/presentation/currentSlide` in local state; standalone and chat hosts now resync slide visibility and an accessible slide counter after local actions, without an agent request.
- Keep the server data model, snapshots, SSE protocol, and action context unchanged by local actions. Do not expose `@call`, arbitrary functions, or general-purpose code execution.
- Both hosts now have a host-owned Present toggle using the browser Fullscreen API with a CSS fallback; Escape exits fallback mode. No component can control fullscreen or arbitrary dimensions/styles. Validate fullscreen/escape behavior in real browsers.
- Coverage: server validation positive/negative tests cover visibility and local operations; Node tests cover visibility, local set/increment, bounds, scalar restrictions, host callback timing, stale local controls, shared host slide selection/counter clamping, and no agent callback. The slide-sync helper is shared by standalone and chat hosts. Browser fullscreen and keyboard/accessibility checks remain outstanding.

### P2 — `DataTable` (highest-value new component)

Implemented as a read-only, schema-driven table for query results and summaries:

```json
{"id":"results","component":"DataTable","caption":"Query results","columns":[
  {"key":"name","label":"Name"},
  {"key":"status","label":"Status","align":"center"}
],"rows":{"@path":"/results/rows"},"emptyText":"No results"}
```

- `caption` is required. `columns` contains 1–12 ordered entries with unique keys, nonblank labels, and optional `align` (`start`, `center`, `end`; default `start`). Caption, keys and labels are nonblank literal strings; those strings, `emptyText`, and string cells are limited to 512 UTF-8 bytes each.
- `rows` contains only `@path`, a non-root JSON pointer of at most 512 bytes into the same surface. Set it with `updateDataModel`. Missing, null, and empty rows display `emptyText` (default “No results”).
- Rows contain up to 100 objects. Displayed cells are strings, finite numbers, booleans or null; missing and null cells show an em dash. Cells render as text, not HTML. Server validation checks existing data when binding a table and rejects invalid updates before applying them.
- Both hosts use a semantic table with a caption and a keyboard-focusable horizontal-scrolling region. A 5,000-cell render budget (including headers) bounds repeated tables. Sorting, filtering, selection, pagination and editing are deferred.

### P3 — basic data visualization primitives

#### `Badge`

A compact, read-only state label, rendered by the shared renderer in both hosts:

```json
{"id":"status","component":"Badge","label":"Ready","tone":"success"}
```

Or with a bound label and the default tone:

```json
{"id":"bound-status","component":"Badge","label":{"@path":"/status/label"}}
```

- `label` is required: either a nonblank literal string of at most 128 UTF-8 bytes, or a single-key `{"@path": ...}` binding containing a valid non-root JSON pointer of at most 512 UTF-8 bytes into the same surface. Reject invalid literal labels and malformed bindings during validation.
- A bound label resolving to a missing, non-string, blank, or over-128-byte value displays an em dash. Render labels as text, never HTML.
- `tone` is optional and literal only: `neutral`, `info`, `success`, `warning`, or `error`; it defaults to `neutral`. Use design tokens, not arbitrary colors or styles. The label must convey the status meaning; color alone must not carry it.
- Badge is agent-owned content. In the design, trusted navigation and permission controls remain host-owned; this slice does not implement a new trust boundary.
- Data-model updates can patch a bound Badge's DOM in place when no other rendered binding is affected. Structural and snapshot updates, and data updates affecting other components, use a full surface render. Focus preservation is intentionally scoped to the in-place case, not guaranteed across full renders.

Acceptance checks include validation of literals, bindings, pointer syntax and byte limits; all fallback cases and tones; text escaping and accessible status meaning; and parity in both hosts. Exercise in-place updates alongside structural, snapshot and mixed-component updates, including focus behavior within the stated scope.

#### `Progress`

Use for progress on a concrete task. A native `<progress>` element exposes its accessible name and percentage:

```json
{"id":"tests","component":"Progress","label":"Running tests","value":{"@path":"/tests/percent"}}
```

- `label` is a required nonblank literal string of at most 128 UTF-8 bytes, shown as text and used as the accessible name.
- `value` is required: a finite literal number between 0 and 100 inclusive, or a single-key `@path` binding using a valid non-root JSON pointer of at most 512 bytes. Values are percentages.
- Missing, nonnumeric, nonfinite, or out-of-range bound values display indeterminate progress with “In progress”; they are never silently clamped or reported as complete. Values of 0 and 100 are determinate.
- Bound updates can patch the native progress element in place when no other non-live rendered binding is affected. Structural/snapshot updates and mixed updates can still re-render the surface; no global focus guarantee is implied.

#### Other candidates

- `List` / `ListItem`: concise repeated key-value or bullet summaries, only after deciding how iteration is represented (avoid adding a template language casually).
- `Alert` / `Notice`: standard informational, warning, error and success presentation.

Avoid arbitrary colors/styles and HTML props; use constrained enums and design tokens. For adaptive presentation, honor explicit user preferences and use progressive disclosure without overriding local user choices.

### P4 — form completeness

- `Select` for enumerated choices, with bound value and explicit options.
- `TextArea` for multiline input; validation constraints only if consistently supported.
- `RadioGroup` where a small mutually exclusive set is more usable than a select.
- `Form` grouping/submission semantics only if current button-action submission proves insufficient. Establish a reliable way to include local bound values in action context before broadening input types.

Keep validation and action payloads explicit; do not implement hidden client-side business logic.

#### Current form and action contract

- `TextField.value` and `CheckBox.checked` bindings edit the current host's local data model (strings and booleans, respectively). A literal checkbox does not write back. These edits are not sent to the server automatically, and other controls bound to the same path are not automatically refreshed by an input edit. TextField labels now use a component-derived `for`/`id` association; checkbox labels already use the same native association pattern.
- A button submits only values explicitly included in `action.event.context`. At click time, each direct context value of the form `{"@path":"/form/field"}` is resolved against that host's local model; nested bindings are not recursively resolved. JSON types are preserved, missing values are omitted during serialization, and null remains null. Example:

  ```json
  {"id":"send","component":"Button","label":"Submit","action":{"event":{"name":"submit_form","context":{"name":{"@path":"/form/name"},"confirmed":{"@path":"/form/confirmed"}}}}}
  ```

- Bind form fields to non-root JSON pointers, with valid `~0` and `~1` escapes. Missing intermediate objects are created on edit; arrays can only be updated at existing canonical indices. The legacy read-only root aliases `""` and `"/"` cannot be edited. Server validation now rejects malformed/root/unsafe TextField and CheckBox bindings and permits only one valid `@path` or `/local/...` `@local` source. Browser edits validate the full write path before mutation, preventing invalid array indices from leaving partially-created objects behind.
- Local edits are per browser host and can be overwritten by a server update to the same path or lost on a snapshot/reconnect or surface deletion. They are not synchronized between chat and standalone hosts. Action context and `userMessage` are client-supplied: matching the current button ID and action name is a staleness check, not authorization or replay protection. `permission_decision` is handled separately by the permission gate.
- Both hosts have regression tests for local text/checkbox edits, explicit shallow context, missing/null values and snapshot replacement. Accessibility is addressed: inputs have `name` attributes matching their `id`, and fall back to `aria-label` using the component id when label text resolves to empty. Node tests cover label association, `name` attributes, and aria-label fallback. Real-browser accessibility/parity checks remain outstanding.
- **Implemented slice:** server validation rejects malformed/root/unsafe editable pointers and invalid @local scope; Node regression tests verify root, out-of-range and non-canonical array paths do not mutate state, while valid object creation and canonical existing array indices still work. New controls remain deferred. The broader host integration and real-browser accessibility checks remain open.

### P5 — optional richer displays

- `KeyValue` / `DescriptionList` for object summaries.
- `Tabs` or `Accordion` only if surface complexity warrants navigation; define focus and state persistence.
- Charts are not a near-term priority. If needed, choose a constrained data contract and vetted renderer rather than accepting model-generated SVG/HTML or executable code.

## Sequencing and acceptance criteria

1. **Lock scope and contracts:** shared renderer and independent host boundaries; schema/data limits; action and binding behavior; catalog documentation source of truth. The v1.0 compatibility matrix and separate interop gate are recorded above.
2. **Test harness and hardening:** Zig unit/integration tests and Node renderer tests are both part of `zig build test`; `zig build test-web` runs the browser-side suite alone. Expand golden wire fixtures, real-browser parity/accessibility tests, resource bounds, and lifecycle coverage next.
3. **Presenter use case:** source audit confirmed the gaps listed above. The implementation now has isolated client-only local state, explicit `@path`/`@local` bindings for text and visibility, bounded local button operations, and host-owned fullscreen. Use these general primitives for Previous/Next, slide visibility, and counters without SSE or an agent turn; both hosts now synchronize the selected slide after local actions using the shared `a2ui-presenter.js` host helper. The helper and proxy asset route have regression coverage. Verify fullscreen in real browsers; assess scoped arrow-key shortcuts, images, and dividers as follow-up polish.
4. **DataTable vertical slice:** server validation, model instructions, and shared renderer implementation are in place; Node tests now cover semantic/keyboard-focusable markup, text-only cells, alignment, missing/null cells, and empty states. Standalone/chat host integration and real-browser checks remain outstanding.
5. **Small utility components:** Badge, Progress, and Alert have server-side validation tests and shared-renderer Node regression coverage for bound updates, determinate/indeterminate progress, mixed live bindings, text-only rendering, and ARIA roles. Add equivalent standalone/chat host integration checks and perform the planned visual/accessibility pass before treating parity as fully verified.
6. **Form controls:** action-context semantics are documented and shared-renderer tests verify local input updates, label association, and explicit context resolution. The whole form is not submitted automatically. Editable-binding pointer validation, browser no-mutation coverage, and input accessibility (name attributes, aria-label fallback) are implemented and tested. **Next: consider Select/TextArea/RadioGroup one at a time** based on demonstrated agent use cases; perform a real-browser accessibility/parity pass before treating form controls as fully verified.
7. **Reassess:** gather usage feedback before lists, tabs or charts; do not expand catalog speculatively.
8. **A2UI v1.0 interoperability (separate, not currently approved):** decide whether external SDK/client compatibility is a project goal. If yes, scope protocol/schema conformance before adopting additional official Basic Catalog components. If no, retain the explicit Franky-subset contract and keep the compatibility matrix current.

A component is complete only when it has: documented wire shape; server-side type/required-field validation; prompt/catalog example; shared renderer implementation; accessibility/responsive behavior; positive and negative tests; limits for potentially unbounded data; and regression checks in both hosts.

## Explicit non-goals

- Do not embed `/a2ui.html` in chat or redesign the existing chat panel.
- Do not remove the standalone route or change which surfaces either host displays as part of renderer consolidation.
- Do not add arbitrary HTML, JavaScript, CSS, `@call`, or model-controlled executable templates.
- Do not pursue external A2UI renderer interoperability unless the project changes its current bespoke-renderer decision.
