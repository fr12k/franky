//! tool_search tool — v3.x deferred tool loading.
//!
//! Allows the model to search for and load deferred tools (MCP tools
//! marked with `defer_loading=true`) on demand.
//!
//! Query forms:
//!   - `select:mcp__jira__add_comment,mcp__jira__get_issue` — exact names
//!   - `jira comment` — keyword search over name/description/param names
//!   - `+github pull request` — require `github` in name, rank by rest
//!
//! Returns a ToolResult whose `details_json` records the loaded tools.
//! Activated tools appear in subsequent turns' tool lists.

const std = @import("std");
const ct = @import("../types.zig");
const at = ct.agent.types;
const ai = ct.ai;
const common = @import("common.zig");

/// Context passed via AgentTool.ctx — holds the ActiveToolSet and all
/// discoverable deferred tools.
pub const ToolSearchCtx = struct {
    active_tool_set: *at.ActiveToolSet,
    deferred_tools: []const at.AgentTool,
    io: std.Io,
};

/// Search query kinds.
const QueryKind = enum { exact, keyword, scoped };

/// Parsed query structure.
const Query = struct {
    kind: QueryKind = .keyword,
    terms: []const u8,
    scope: ?[]const u8 = null,
};

/// Parse the user's query string into a structured Query.
fn parseQuery(query: []const u8) !Query {
    // select: — exact name
    if (std.mem.startsWith(u8, query, "select:")) {
        return .{ .kind = .exact, .terms = query[7..] };
    }
    // +token — scoped search
    if (query.len > 0 and query[0] == '+') {
        const rest = query[1..];
        const space_idx = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
        const scope = rest[0..space_idx];
        const terms = rest[space_idx..];
        return .{ .kind = .scoped, .scope = scope, .terms = terms };
    }
    // plain keyword search
    return .{ .kind = .keyword, .terms = query };
}

/// Run a keyword search over deferred tools.
/// Returns indices of matching tools, sorted by match score descending.
fn keywordSearch(
    tools: []const at.AgentTool,
    terms: []const u8,
    scope: ?[]const u8,
    max_results: u32,
    allocator: std.mem.Allocator,
) ![]u32 {
    // Split search terms by spaces.
    var terms_list = try std.ArrayList([]const u8).initCapacity(allocator, terms.len);
    defer terms_list.deinit(allocator);

    var remaining = terms;
    while (remaining.len > 0) {
        const idx = std.mem.indexOfScalar(u8, remaining, ' ') orelse remaining.len;
        const term = remaining[0..idx];
        remaining = remaining[idx..];
        if (remaining.len > 0) remaining = remaining[1..];
        if (term.len > 0) try terms_list.append(allocator, term);
    }
    if (terms_list.items.len == 0) return allocator.alloc(u32, 0);

    // Score each tool by number of matching terms.
    var results: std.ArrayList(struct { idx: u32, score: u32 }) = .empty;
    defer results.deinit(allocator);

    for (tools, 0..) |t, idx| {
        if (scope) |s| {
            if (std.mem.indexOf(u8, t.name, s) == null) continue;
        }
        var matched: u32 = 0;
        // Search over name, description, parameter names (via parameters_json)
        const haystack = try std.fmt.allocPrint(allocator, "{s} {s} {s}", .{
            t.name,
            t.description,
            t.parameters_json,
        });
        defer allocator.free(haystack);
        for (terms_list.items) |term| {
            if (std.mem.indexOf(u8, haystack, term) != null) {
                matched += 1;
            }
        }
        if (matched > 0) {
            try results.append(allocator, .{ .idx = @intCast(idx), .score = matched });
        }
    }

    // Sort by score descending (insertion sort — small n).
    for (results.items, 0..) |_, i| {
        for (results.items[i + 1 ..], i + 1..) |r2, j| {
            if (r2.score > results.items[i].score) {
                const current = results.items[i];
                results.items[i] = r2;
                results.items[j] = current;
            }
        }
    }

    // Take top max_results.
    const limit: u32 = if (results.items.len <= max_results) @intCast(results.items.len) else @intCast(max_results);
    var out = try allocator.alloc(u32, limit);
    for (results.items[0..limit], 0..) |r, i| out[i] = r.idx;
    return out[0..limit];
}

/// Parse tool arguments as JSON, including escaped query characters.
/// The returned string is owned by the caller's arena.
fn extractQuery(arena: std.mem.Allocator, args_json: []const u8) ![]const u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, args_json, .{});
    if (parsed.value != .object) return error.MissingQuery;
    const query = parsed.value.object.get("query") orelse return error.MissingQuery;
    if (query != .string) return error.MissingQuery;
    return query.string;
}

const SelectedTool = struct {
    name: []const u8,
    description: []const u8,
    status: []const u8,
};

/// Resolve a comma-separated selection in the order provided. Unknown names
/// are reported without preventing known names from being loaded.
fn selectTools(
    allocator: std.mem.Allocator,
    ctx: *ToolSearchCtx,
    names: []const u8,
) !at.ToolResult {
    // Validate before activating anything, so an empty name cannot cause a
    // partially applied selection.
    var check = std.mem.splitScalar(u8, names, ',');
    while (check.next()) |part| {
        if (std.mem.trim(u8, part, &std.ascii.whitespace).len == 0)
            return common.toolError(allocator, "invalid_args", "select: requires non-empty comma-separated tool names");
    }

    var selected: std.ArrayList(SelectedTool) = .empty;
    defer selected.deinit(allocator);
    var unknown: std.ArrayList([]const u8) = .empty;
    defer unknown.deinit(allocator);
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();

    // Keep activation and result construction atomic: on allocation failure,
    // undo newly appended names before releasing the lock. The search tool is
    // sequential, but the set can also be read by the proxy UI concurrently.
    const active = ctx.active_tool_set;
    active.mutex.lockUncancelable(ctx.io);
    defer active.mutex.unlock(ctx.io);
    const original_len = active.loaded_names.items.len;
    errdefer {
        for (active.loaded_names.items[original_len..]) |name| active.allocator.free(name);
        active.loaded_names.shrinkRetainingCapacity(original_len);
    }

    var parts = std.mem.splitScalar(u8, names, ',');
    while (parts.next()) |part| {
        const name = std.mem.trim(u8, part, &std.ascii.whitespace);
        var found: ?at.AgentTool = null;
        for (ctx.deferred_tools) |t| {
            if (t.defer_loading and std.mem.eql(u8, t.name, name)) {
                found = t;
                break;
            }
        }
        if (found) |t| {
            var added = true;
            for (active.loaded_names.items) |existing| {
                if (std.mem.eql(u8, existing, t.name)) {
                    added = false;
                    break;
                }
            }
            if (added) {
                const owned = try active.allocator.dupe(u8, t.name);
                active.loaded_names.append(active.allocator, owned) catch |err| {
                    active.allocator.free(owned);
                    return err;
                };
            }
            const status: []const u8 = if (added) "loaded" else "already_loaded";
            try selected.append(allocator, .{ .name = t.name, .description = t.description, .status = status });
            // Allocating.Writer can only fail its write when allocation fails.
            text.writer.print("{s}: {s} — {s}\n", .{ if (added) "Loaded" else "Already loaded", t.name, t.description }) catch return error.OutOfMemory;
        } else {
            try unknown.append(allocator, name);
            text.writer.print("Unknown deferred tool: {s}\n", .{name}) catch return error.OutOfMemory;
        }
    }

    const details = try std.json.Stringify.valueAlloc(allocator, .{ .loaded = selected.items, .unknown = unknown.items }, .{});
    errdefer allocator.free(details);
    const message = try text.toOwnedSlice();
    errdefer allocator.free(message);
    const content = try allocator.alloc(ai.types.ContentBlock, 1);
    errdefer allocator.free(content);
    content[0] = .{ .text = .{ .text = message } };
    const is_error = selected.items.len == 0;
    const code = if (is_error) try allocator.dupe(u8, "not_found") else null;
    return .{ .content = content, .details_json = details, .is_error = is_error, .tool_code = code };
}

/// Build ToolResult with loaded tool info.
fn loadedResult(
    allocator: std.mem.Allocator,
    name: []const u8,
    description: []const u8,
) !at.ToolResult {
    const details = try std.json.Stringify.valueAlloc(allocator, .{ .tool = name, .status = "loaded", .description = description }, .{});
    errdefer allocator.free(details);
    const text = try std.fmt.allocPrint(allocator, "Loaded: {s} — {s}", .{ name, description });
    errdefer allocator.free(text);
    const content = try allocator.alloc(ai.types.ContentBlock, 1);
    content[0] = .{ .text = .{ .text = text } };
    return .{
        .content = content,
        .details_json = details,
    };
}

/// Tool execute function.
fn execute(
    self: *const at.AgentTool,
    allocator: std.mem.Allocator,
    _: std.Io,
    call_id: []const u8,
    args_json: []const u8,
    cancel: *ai.stream.Cancel,
    on_update: at.OnUpdate,
) anyerror!at.ToolResult {
    _ = call_id;
    _ = on_update;
    _ = cancel;

    const ctx: *ToolSearchCtx = @ptrCast(@alignCast(self.ctx.?));

    // Keep JSON-backed query strings alive until selection completes.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const query = extractQuery(arena.allocator(), args_json) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return common.toolError(allocator, "missing_query", "tool_search requires a JSON object with a 'query' string argument"),
    };

    const parsed = try parseQuery(query);

    var loaded_idx: ?usize = null;

    switch (parsed.kind) {
        .exact => return selectTools(allocator, ctx, parsed.terms),
        .keyword, .scoped => {
            const matches = try keywordSearch(ctx.deferred_tools, parsed.terms, parsed.scope, 5, allocator);
            defer allocator.free(matches);

            if (matches.len > 0) loaded_idx = matches[0];
        },
    }

    if (loaded_idx) |idx| {
        const tls = ctx.deferred_tools[idx];
        // Mark as loaded in the ActiveToolSet (mutex-guarded).
        _ = try ctx.active_tool_set.tryAdd(ctx.io, tls.name);
        return loadedResult(allocator, tls.name, tls.description);
    }

    // No match.
    const msg = try std.fmt.allocPrint(allocator, "No deferred tool found for query: {s}", .{query});
    defer allocator.free(msg); // toolError formats its own copy

    return common.toolError(allocator, "not_found", msg);
}

/// The caller owns the context and keeps it alive for the tool's lifetime.
pub fn toolWithCtx(ctx: *ToolSearchCtx) at.AgentTool {
    return .{
        .name = "tool_search",
        .description = "Search and load deferred tools. Use 'select:<name>,<name>' for one or more exact names, 'keyword' for keyword search, or '+prefix keyword' to scope to one MCP server.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\"}},\"required\":[\"query\"]}",
        .execution_mode = .sequential,
        .ctx = ctx,
        .execute = execute,
    };
}

/// Return an owned prompt with a stable list independent of activation state.
pub fn appendDeferredNames(allocator: std.mem.Allocator, prompt: []const u8, tools: []const at.AgentTool) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.writer.writeAll(prompt);
    var started = false;
    for (tools) |t| {
        if (!t.defer_loading) continue;
        if (!started) {
            try out.writer.writeAll("\n\n## Deferred tools\nUse tool_search only when you need a deferred tool. Call it with select:<exact name> to load the schema before calling the tool.\n");
            started = true;
        }
        try out.writer.print("- {s}\n", .{t.name});
    }
    return out.toOwnedSlice();
}
