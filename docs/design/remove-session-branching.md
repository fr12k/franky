# Plan: Remove session branching

## Goal

Keep one conversation per session ID, stored in `transcript.jsonl`. Preserve `--resume` and `--continue` for sessions created with the new format. Git branching is unaffected.

This is a breaking change: older session formats do not need to be supported. Do not migrate or delete existing session files automatically.

## Implementation

1. **Remove branching controls and API.** Delete `--fork` and `--checkout` from CLI parsing, configuration, and help. Remove stale `/branch`, `/branches`, and `/checkout` help entries. Remove branching exports from the coding module and SDK.
2. **Simplify persistence.** Remove the session branch tree and snapshot readers and writers. Stop reading and writing `tree.json` and `transcripts/<branch>.jsonl`. Remove `activeBranch` from the session header and `branch` from transcript metadata. Update print and proxy persistence, including incremental saves, while preserving cost state and object references. Bump the affected format versions and report a clear unsupported-format error on attempts to resume old sessions.
3. **Decouple compaction and delete the branching module.** Remove the `pre-compact-*` checkpoint step, the temporary tree used by proxy mode, and the message claiming earlier history is recoverable from a branch. Keep summarization, transcript replacement, and compaction failure handling intact.
4. **Update docs and tests.** Remove branch-specific tests, update wire-format fixtures and current documentation, and document the breaking change.

## Verification

- New sessions save and resume in print and proxy modes without creating `tree.json` or a `transcripts/` directory.
- `--resume` and `--continue` still work with the new session format.
- Removed flags are rejected, and attempts to resume old sessions fail clearly without modifying their files.
- Compaction works without a branch tree; incremental saves, cost state, and object references still round-trip.
- Run `zig build test`.
