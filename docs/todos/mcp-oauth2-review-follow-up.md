# MCP OAuth2 Multi-Model Review: Follow-Up Findings

## Status and scope

This document records follow-up findings from the multi-model review so they can be investigated and addressed independently of the immediate MCP OAuth2 work.

**These are review reports and hypotheses, not a list of proven defects.** Unless an item explicitly says otherwise, its behavior, severity, and affected code paths still need to be verified against the current source and with focused tests. Other agents may already have fixed some items, so re-check current `main` before starting work.

### Confirmed process facts

- The initial review diff was prepared while local `main` was stale. Consequently, that diff included unrelated upstream features and was not a reliable boundary for the MCP OAuth2 feature.
- Findings associated with those unrelated changes are retained below for later triage; inclusion here does not attribute them to the MCP OAuth2 implementation.
- This follow-up is a triage record only. It does not claim that any reported finding has been reproduced, root-caused, or confirmed.

### Triage convention

For each item below, first determine whether it is still present and in scope. Record a reproduction or code reference before treating it as confirmed, then add regression coverage with any fix. Close invalid or already-fixed candidates with a short explanation rather than silently dropping them.

## Non-OAuth review findings

### Proxy subscriber lifecycle and the 32-subscriber limit

- [ ] **Verify the reported subscriber lifecycle leak.** Check whether proxy subscribers are removed on every exit path, including disconnects, cancellation, errors, and shutdown. Determine whether stale entries can accumulate toward the 32-subscriber limit and reject or starve later subscribers.
- [ ] **Close the reported test gap.** Add focused coverage for repeated subscribe/unsubscribe cycles and all termination paths. Exercise behavior at the limit and verify that capacity is reclaimed; a test that only reaches the limit without checking cleanup is insufficient.

### Deferred tools, permissions, and subagent isolation

- [ ] **Verify permission filtering for deferred tools.** Check both discovery and execution: a tool hidden initially but returned later through deferred loading or tool search must still be subject to the applicable permission rules.
- [ ] **Verify subagent role isolation.** Confirm that a subagent receives only the tools allowed for its role and cannot inherit, discover, or invoke a broader parent's denied tools through deferred loading or another indirect path.
- [ ] Add role-based tests covering allowed and denied tools, direct invocation, deferred discovery, and subagent boundaries.

### `mcp_read_skill` namespace

- [ ] **Verify the reported namespace issue.** Check registration, lookup, and invocation of `mcp_read_skill`, including name qualification and possible collisions with other tools or MCP servers. Establish the intended canonical name before changing behavior.
- [ ] Add coverage for namespaced and unqualified references as appropriate, collision handling, and error behavior for an unknown skill.

### `FRANKY_TOOL_SEARCH=false` handling

- [ ] **Verify environment parsing.** Confirm that `FRANKY_TOOL_SEARCH=false` disables tool search rather than being treated as enabled merely because the variable is non-empty.
- [ ] Test unset, empty, `false`, and enabled values using the configuration layer's documented parsing rules. Ensure runtime behavior and any status reporting agree with the parsed value.

### Tool-search scope matching

- [ ] **Verify scope-boundary matching.** Check that search scopes match only their intended exact or hierarchical targets and do not overmatch through raw substring matching or accidental prefix collisions.
- [ ] Add positive and negative cases, including similarly named tools or servers, nested scopes if supported, empty scopes, and unrestricted search.

### Agent-turn checkpoints and `ActiveToolSet` locking

- [ ] **Verify checkpointing on turn errors.** Determine whether an agent turn that ends in an error still leaves a consistent, resumable checkpoint. Check that a failed turn neither loses required progress nor records partial state as successfully completed.
- [ ] **Verify `ActiveToolSet.loadedNames` synchronization.** Review every read and write for the required locking discipline, especially concurrent tool activation, snapshots, and turn/checkpoint serialization. Do not assume a data race exists without checking the actual ownership model.
- [ ] Add an error-path checkpoint/resume test and a concurrency or stress test that exercises `loadedNames` accesses under the project's supported test tooling.

### Session rewrite integrity and durability

Treat the following as separate verification tasks; they should not be collapsed into one happy-path rewrite test.

- [ ] **Cost state:** verify that rewrite preserves or deliberately recomputes token/cost accounting, without dropping historical usage or double-counting it after resume.
- [ ] **Branch errors:** verify that failures while reading, writing, or switching branches are propagated and leave the original session usable. Check error messages and cleanup of partial state.
- [ ] **Header active branch:** verify that rewritten session metadata identifies the actual active branch and remains consistent with the branch contents after resume.
- [ ] **Raw tool arguments:** verify that rewrite retains the original raw tool-call arguments where required, rather than replacing them with lossy formatting or normalized data that changes replay behavior.
- [ ] **Object-store durability:** verify the required persistence ordering for objects referenced by a rewritten session. A session must not become durable while referencing objects that can still be lost; check flush/sync, atomic publication, and failure recovery according to the storage contract.
- [ ] Add interruption/failure-injection tests as well as round-trip tests covering branch selection, accounting, replay, and process restart.

### Print mode after session resume

- [ ] **Verify the reported stale-output behavior.** Resume a session in print mode and determine whether old messages or a previous response can be emitted again instead of, or in addition to, output for the new turn.
- [ ] Add a regression test with a non-trivial prior session, a new prompt, and explicit assertions about exactly which content is printed. Include an error/interrupted prior turn if resume supports one.

### Broad mode-test skip

- [ ] **Narrow the reported broad skip in mode tests.** Identify the precise unsupported platform or precondition and skip only the affected cases. Do not let one environment limitation suppress unrelated mode coverage.
- [ ] Ensure skipped tests remain visible in test output and that the core behavior runs in at least one supported CI environment.

### Cross-cutting test coverage gaps

- [ ] Convert each confirmed issue above into a focused regression test that fails before the fix and passes afterward.
- [ ] Prioritize adversarial paths over happy paths: cleanup after errors, repeated lifecycle operations, denied permissions, concurrent access, process restart, partial writes, and resume after an interrupted turn.
- [ ] Check integration boundaries, not only individual helpers: configuration to runtime behavior, tool discovery to invocation, rewrite to storage to resume, and session resume to print output.
- [ ] Before adding broad suites, identify existing tests that already cover the behavior and extend those where practical. Record any remaining untestable or environment-specific gap explicitly.

## Lower-priority MCP OAuth2 follow-up candidates

These candidates came from the review but may already be handled by other agents or may be intentional design trade-offs. **All require verification against current code and the intended threat model; none is asserted here to be a confirmed defect.**

- [ ] **Error mapping:** verify that OAuth and HTTP failures map to stable, actionable errors without losing useful categories, exposing secrets, or misclassifying user cancellation, denial, timeout, and server failure.
- [ ] **Dynamic client registration grant types:** verify that registration requests and accepted responses advertise the grant types the client actually supports and uses, including refresh behavior where applicable. Check interoperability with strict authorization servers.
- [ ] **Loopback callback denial of service and slow clients:** verify callback listener binding, connection/concurrency bounds, header/body limits, read/write and overall timeouts, and shutdown behavior. Check whether unsolicited or slow loopback connections can block the authorization flow or exhaust resources.
- [ ] **Browser process reaping:** verify browser-launch process ownership and cleanup across success, failure, cancellation, and timeout. Check for leaked or zombie child processes without killing a browser process the application does not own.
- [ ] **HTTPS redirect restrictions:** verify redirect URI and authorization-flow validation against the intended policy, including any loopback HTTP exception. Check that redirects cannot silently downgrade transport or broaden acceptable destinations beyond the specification.
- [ ] **Cache durability and locking:** verify concurrent-process access, atomic updates, file permissions, corruption handling, and the persistence guarantees of OAuth client/token caches. Determine whether locking is required and whether credentials can be lost, exposed, or read in a partially written state.

When one of these is picked up, first note whether it is already fixed, invalid by design, or reproducible. Link the resulting change or investigation back to this list.
