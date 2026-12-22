//! Agent layer types — §4 of the spec.

const std = @import("std");
const ai = struct {
    pub const types = @import("../ai/types.zig");
    pub const errors = @import("../ai/errors.zig");
    pub const stream = @import("../ai/stream.zig");
    pub const channel = @import("../ai/channel.zig");
};

pub const ToolResult = struct {
    /// Content blocks produced by the tool (text/image). Owned.
    content: []ai.types.ContentBlock,
    /// Opaque renderer metadata (diff, table, …) — not shown to the model.
    details_json: ?[]const u8 = null,
    is_error: bool = false,
    /// §F.2 — tool-specific sub-code (`edit_no_match`,
    /// `path_escape_workspace`, `bash_timeout`, …) when `is_error`
    /// is true. Callers that escalate a tool error to an
    /// `agent_error` stream event copy this into
    /// `ErrorDetails.tool_code` while the top-level `code` stays
    /// `.tool_runtime`. Owned by the result's allocator.
    tool_code: ?[]const u8 = null,
    /// Ask the loop to stop after this tool's batch completes.
    terminate: bool = false,
    /// v1.32.0 — lines added/removed by file-mutating tools
    /// (`edit`, `write`). 0 for non-mutating tools and error results.
    /// Aggregated by the agent loop into `CostState` for the
    /// `cost-state` transcript line.
    lines_added: u64 = 0,
    lines_removed: u64 = 0,

    pub fn deinit(self: *ToolResult, allocator: std.mem.Allocator) void {
        for (self.content) |cb| cb.deinit(allocator);
        allocator.free(self.content);
        if (self.details_json) |s| allocator.free(s);
        if (self.tool_code) |s| allocator.free(s);
    }
};

pub const ExecutionMode = enum { sequential, parallel };

/// Stable wire-format constant for the `tool_code` value the
/// runtime role gate emits. Web UI / RPC clients key off this
/// string to render denials distinctly from generic tool errors.
pub const role_denied_code = "role_denied";

/// Update streamed from tool execution into the event stream.
pub const ToolUpdate = struct {
    /// Free-form JSON blob the tool wants the UI to render as progress.
    json: []const u8,
};

pub const OnUpdateFn = *const fn (userdata: ?*anyopaque, update: ToolUpdate) void;

pub const OnUpdate = struct {
    ctx: ?*anyopaque = null,
    call: ?OnUpdateFn = null,

    pub fn push(self: OnUpdate, update: ToolUpdate) void {
        if (self.call) |f| f(self.ctx, update);
    }
};

pub const AgentMessage = ai.types.Message;

pub const AgentChannel = ai.channel.Channel(AgentEvent);

// ─── Compression injection contract ──────────────────────────────
//
// The agent loop compresses tool results before they enter the
// transcript, but the compression *strategy* (zompress config, CCR
// store, stats collector) is a coding-layer concern. To avoid a
// cycle (`agent → coding → agent`), the loop holds an opaque
// function pointer + context. The coding layer provides the
// concrete implementation (`coding/compression.zig::compressToolResult`
// wrapped in a thin adapter) and bundles its config/store/stats
// into the context struct.
//
// The function is infallible from the loop's perspective — on
// internal failure the implementation returns a passthrough copy.

/// Compress a tool result's text content blocks. Returns a NEW
/// `ToolResult`; the caller frees the original. Non-text blocks
/// pass through unchanged. `ctx` is the opaque bundle the coding
/// layer allocated (typically `*CompressionContext` from
/// `coding/compression.zig`).
pub const CompressToolResultFn = *const fn (
    allocator: std.mem.Allocator,
    result: *const ToolResult,
    ctx: ?*anyopaque,
) ToolResult;

// ─── Loop hook contract types ───────────────────────────────────
//
// These types form the contract between the agent loop and its
// callers (mode drivers, security gates, permission prompters).
// They live here — in the contract module — rather than in
// `loop.zig` so that downstream packages (`coding/security/*`,
// `coding/session/compaction.zig`) can depend on `agent/types.zig`
// alone without pulling the 2800-line loop implementation. This
// keeps the `ai → agent → coding` layering one-way: the loop is
// runtime, these are contract.

/// Decision returned by `before_tool_call` hooks. `block = true`
/// prevents the tool from executing; `reason_text` is surfaced to
/// the model in the tool-result message.
pub const HookDecision = struct {
    block: bool = false,
    reason_text: ?[]const u8 = null,
};

/// Decision from the runtime role gate. The mode-level driver
/// provides a callback that returns non-null when a tool name
/// (not present in this session's registered tools) is a known
/// built-in disabled by the active role. The loop then emits a
/// structured `role_denied` `tool_execution_end` instead of the
/// generic "unknown tool" path — catches the case where the
/// model emits a `tool_call` from prior-conversation memory or
/// training data for a tool that exists only in higher roles.
pub const RoleDenial = struct {
    current_role: []const u8,
    /// Lowest role that would re-enable this tool, when known.
    /// E.g. `bash` → `code`. Surfaces as a remedy hint.
    min_role: ?[]const u8 = null,
};

pub const RoleDeniedFn = *const fn (
    userdata: ?*anyopaque,
    tool_name: []const u8,
) ?RoleDenial;

pub const BeforeToolCallFn = *const fn (
    userdata: ?*anyopaque,
    tool: *const AgentTool,
    call_id: []const u8,
    args_json: []const u8,
) HookDecision;

pub const AfterToolCallFn = *const fn (
    userdata: ?*anyopaque,
    tool: *const AgentTool,
    call_id: []const u8,
    result: *ToolResult,
) void;

/// Ordered sequence of messages that forms the conversation context.
///
/// Callers seed it with prior history; the loop appends assistant and
/// tool-result messages. Ownership of each message is transferred to
/// `messages` — caller deinits the whole thing with `Transcript.deinit`.
pub const Transcript = struct {
    allocator: std.mem.Allocator,
    messages: std.ArrayList(AgentMessage) = .empty,
    /// v1.32.0 — session cost-state accumulator, restored from the
    /// `cost-state` line on `readTranscript` so resumed sessions keep
    /// their cumulative durations / line counts / start time. `null`
    /// when the transcript has no cost-state line (fresh session or
    /// pre-v1.32 transcript).
    cost_state: ?ai.types.CostState = null,

    pub fn init(allocator: std.mem.Allocator) Transcript {
        return .{ .allocator = allocator };
    }
    pub fn deinit(self: *Transcript) void {
        for (self.messages.items) |*m| m.deinit(self.allocator);
        self.messages.deinit(self.allocator);
    }
    pub fn append(self: *Transcript, msg: AgentMessage) !void {
        try self.messages.append(self.allocator, msg);
    }
};

/// Tool vtable interface. Tools carry opaque state via `ctx`.
pub const AgentTool = struct {
    name: []const u8,
    description: []const u8,
    parameters_json: []const u8,
    execution_mode: ExecutionMode = .parallel,
    ctx: ?*anyopaque = null,
    /// When true, the tool's result is never compressed even if compression
    /// is enabled. Use this for tools whose output must remain intact for
    /// the LLM to verify its own actions (e.g. edit/write confirmations).
    skip_compression: bool = false,
    /// When true, this tool is deferred and loaded on demand via tool_search.
    /// Built-in tools (read, write, edit, bash, etc.) are always eager;
    /// only MCP tools (`mcp__*`) are marked deferred when `--tool-search=on`.
    defer_loading: bool = false,
    /// An optional hint used by the tool_search ranking (BM25 over name,
    /// description, parameter names). If empty, the tool name itself is
    /// used for ranking. Set this on MCP tools discovered from the server
    /// to improve search relevance.
    search_hint: []const u8 = "",
    /// Runs the tool. Arguments arrive as a JSON string (authoritative).
    /// `on_update` may be invoked any number of times to stream progress.
    /// Returns a `ToolResult`; throwing is allowed — the loop will catch
    /// and wrap it as an error result (§4.5).
    execute: *const fn (
        tool: *const AgentTool,
        allocator: std.mem.Allocator,
        io: std.Io,
        call_id: []const u8,
        args_json: []const u8,
        cancel: *ai.stream.Cancel,
        on_update: OnUpdate,
    ) anyerror!ToolResult,
};

// v3.x — Tool search: per-session set of loaded deferred tools.
// This is a lightweight registry (not a full Channel) that tracks which
// deferred tools have been activated. It is mutex-guarded for concurrent
// access from the loop worker thread and any tool_search calls.
pub const ActiveToolSet = struct {
    allocator: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    /// The loaded tool names (owned). Kept in activation order for prompt
    // cache stability — new tools are appended, never removed.
    loaded_names: std.ArrayList([]const u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) ActiveToolSet {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ActiveToolSet) void {
        for (self.loaded_names.items) |name| self.allocator.free(name);
        self.loaded_names.deinit(self.allocator);
    }

    /// Returns true if the name was newly added (was not already loaded).
    pub fn tryAdd(self: *ActiveToolSet, io: std.Io, name: []const u8) !bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        // Check if already present (linear scan is fine; set is small).
        for (self.loaded_names.items) |existing| {
            if (std.mem.eql(u8, existing, name)) return false;
        }
        const owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned);
        try self.loaded_names.append(self.allocator, owned);
        return true;
    }

    pub fn contains(self: *ActiveToolSet, io: std.Io, name: []const u8) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.loaded_names.items) |existing| {
            if (std.mem.eql(u8, existing, name)) return true;
        }
        return false;
    }

    pub fn loadedNames(self: *ActiveToolSet) []const []const u8 {
        return self.loaded_names.items;
    }
};

pub const AgentEventKind = enum {
    turn_start,
    message_start,
    message_update,
    message_end,
    tool_execution_start,
    tool_execution_update,
    tool_execution_end,
    /// v1.11.1 — pause-and-prompt for the permission overlay
    /// (§5.11). Emitted from `before_tool_call` when policy says
    /// `ask`; mode drivers handle the prompt and call back via
    /// `permissions.PermissionPrompter.resolve`. The worker
    /// thread blocks on a `Condition` until then.
    tool_permission_request,
    turn_end,
    /// vN — emitted when the loop was interrupted gracefully
    /// (stop-requested flag set) after the current turn finished.
    /// Consumers (UI) can use this to show "turn stopped" vs
    /// "turn ended naturally" vs "turn cancelled". The transcript
    /// up to this point is preserved; no error is logged.
    agent_interrupted,
    /// §6.13 — provider retry in progress.
    provider_retry,
    agent_error,
    /// An MCP server needs OAuth authorization. Emitted during tool
    /// discovery; carries the authorization URL (PKCE challenge +
    /// state — safe to display, never a credential).
    oauth_authorization,
};

pub const MessageUpdateDelta = union(enum) {
    text: struct { block_index: u32, delta: []const u8 },
    thinking: struct { block_index: u32, delta: []const u8 },
    toolcall_args: struct { block_index: u32, delta: []const u8 },
};

pub const AgentEvent = union(AgentEventKind) {
    turn_start: void,
    message_start: struct {
        role: ai.types.Role,
        /// Custom role string when role == .custom. Owned.
        custom_role: ?[]const u8 = null,
    },
    message_update: MessageUpdateDelta,
    /// Payload is the finalized message. Owned by the event.
    message_end: ai.types.Message,
    tool_execution_start: struct {
        call_id: []const u8,
        name: []const u8,
        args_json: []const u8,
    },
    tool_execution_update: struct {
        call_id: []const u8,
        update_json: []const u8,
    },
    tool_execution_end: struct {
        call_id: []const u8,
        result: ToolResult,
    },
    tool_permission_request: struct {
        call_id: []const u8,
        tool_name: []const u8,
        /// Raw arguments JSON the model emitted — clients use it
        /// to render `bash: rm -rf /tmp/foo` in the prompt.
        args_json: []const u8,
        /// Best-effort verb fingerprint (`fingerprintBash` for
        /// bash; tool name for everything else). Surfaces the
        /// "this is what an `always_*` decision will remember"
        /// hint without forcing every client to re-implement
        /// fingerprint logic.
        fingerprint: []const u8,
    },
    turn_end: void,
    agent_interrupted: void,
    /// §6.13 — provider is being retried after a retryable error.
    /// Non-terminal; loop forwards this from the stream to the
    /// agent event channel so subscribers see \"retrying in Ns\".
    /// String fields are owned and freed via `deinit`.
    provider_retry: struct {
        attempt: u32,
        max_attempts: u32,
        delay_ms: u32,
        reason: ai.errors.Code,
        provider_code: ?[]const u8 = null,
        provider_message: ?[]const u8 = null,
        http_status: ?u16 = null,
    },
    agent_error: ai.errors.ErrorDetails,
    /// MCP OAuth consent prompt. The URL is the authorization URL —
    /// safe to display (PKCE challenge + state, no credential).
    /// String fields are owned and freed via `deinit`.
    oauth_authorization: struct {
        server_name: []const u8,
        url: []const u8,
        expires_in_s: u32,
    },

    pub fn isTerminal(self: AgentEvent) bool {
        return switch (self) {
            .agent_error => |d| d.is_fatal,
            .agent_interrupted => true,
            else => false,
        };
    }

    pub fn deinit(self: AgentEvent, allocator: std.mem.Allocator) void {
        switch (self) {
            .turn_start, .turn_end, .agent_interrupted => {},
            .provider_retry => |r| {
                if (r.provider_code) |v| allocator.free(v);
                if (r.provider_message) |v| allocator.free(v);
            },
            .message_start => |s| if (s.custom_role) |v| allocator.free(v),
            .message_update => |m| switch (m) {
                .text => |t| allocator.free(t.delta),
                .thinking => |t| allocator.free(t.delta),
                .toolcall_args => |t| allocator.free(t.delta),
            },
            .message_end => |m| {
                var mut = m;
                mut.deinit(allocator);
            },
            .tool_execution_start => |s| {
                allocator.free(s.call_id);
                allocator.free(s.name);
                allocator.free(s.args_json);
            },
            .tool_execution_update => |u| {
                allocator.free(u.call_id);
                allocator.free(u.update_json);
            },
            .tool_execution_end => |e| {
                allocator.free(e.call_id);
                var r = e.result;
                r.deinit(allocator);
            },
            .tool_permission_request => |r| {
                allocator.free(r.call_id);
                allocator.free(r.tool_name);
                allocator.free(r.args_json);
                allocator.free(r.fingerprint);
            },
            .agent_error => |d| {
                allocator.free(d.message);
                if (d.tool_code) |v| allocator.free(v);
                if (d.provider_code) |v| allocator.free(v);
                if (d.provider_message) |v| allocator.free(v);
            },
            .oauth_authorization => |o| {
                allocator.free(o.server_name);
                allocator.free(o.url);
            },
        }
    }
};

test "AgentEvent.deinit round-trips" {
    const gpa = @import("../global_allocator.zig").gpa;
    const ev = AgentEvent{
        .tool_execution_start = .{
            .call_id = try gpa.dupe(u8, "id-1"),
            .name = try gpa.dupe(u8, "read"),
            .args_json = try gpa.dupe(u8, "{}"),
        },
    };
    ev.deinit(gpa);
}
