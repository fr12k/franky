# MCP instructions and skills: implementation plan

## Design

Use one MCP session catalog for server instructions, skill descriptors, and
transport state. Do not put instructions or skills behind `tool_search`: it
activates deferred tool schemas, may be disabled, and is incompatible with
MCP code mode.

- Server instructions are available in every agent mode's system prompt.
- A bounded skill catalog is available in the prompt; contents are read on
  demand, not injected automatically.
- `mcp_read_skill` is a normal permission-checked agent tool. MCP code mode
  also exposes the read through its existing bridge/SDK.
- Tool search retains its current activation contract.

## Phases

### 1. Client, catalog, and renderer

- Parse bounded `initialize.result.instructions`.
- Discover `skill://` resources from servers advertising resource support.
- Implement validated `resources/read` for exact server/URI pairs and bounded
  text content.
- Render one shared, server-labelled prompt section with untrusted remote
  guidance clearly separated from local instructions and skills.
- Test instructions, resource-only servers, exact reads, invalid content,
  and partial discovery failure without invoking workflow tools.

Gate: `zig build`, `zig build test`, local commit.

### 2. Shared agent-tool wiring

- Register `mcp_read_skill` from shared discovery whenever skills exist,
  including resource-only servers.
- Keep raw MCP tools intact for code mode and deferred tool search.
- Apply existing permission rules to reads and return structured tool errors.

Gate: `zig build`, `zig build test`, local commit.

### 3. All agent modes and documentation

- Render the shared MCP section in print, proxy, RPC, and the shared
  subagent prompt path, avoiding duplicate sections.
- Expose skill reads in MCP code mode through its existing bridge/SDK.
- Add per-mode coverage, including tool-search and code-mode paths.
- Document discovery, on-demand reads, permissions, and the distinction from
  local skills and MCP prompts (prompts are out of scope for this change).

Gate: `zig build`, `zig build test`, local commit.

The cowork fixture provides instructions and two `skill://` resources.
Verification never calls `sandbox_start` or `schedule_create`.
