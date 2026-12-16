//! Deferred tool-search integration tests.
const std = @import("std");
const franky = @import("franky");
const at = franky.agent.types;
const ai = franky.ai;
const search = franky.coding.tools.tool_search;
const testing = std.testing;

fn unusedExecute(
    _: *const at.AgentTool,
    _: std.mem.Allocator,
    _: std.Io,
    _: []const u8,
    _: []const u8,
    _: *ai.stream.Cancel,
    _: at.OnUpdate,
) anyerror!at.ToolResult {
    return error.UnexpectedExecution;
}

fn deferredTool(name: []const u8, description: []const u8) at.AgentTool {
    return .{
        .name = name,
        .description = description,
        .parameters_json = "{}",
        .defer_loading = true,
        .execute = unusedExecute,
    };
}

fn run(tool: *const at.AgentTool, io: std.Io, args: []const u8) !at.ToolResult {
    var cancel: ai.stream.Cancel = .{};
    return tool.execute(tool, testing.allocator, io, "search", args, &cancel, .{});
}

fn resultText(result: at.ToolResult) []const u8 {
    return result.content[0].text.text;
}

fn runSelectionWithFailingAllocator(allocator: std.mem.Allocator, io: std.Io) !void {
    var active = at.ActiveToolSet.init(allocator);
    defer active.deinit();
    const tools = [_]at.AgentTool{ deferredTool("mcp__tracker__one", "First"), deferredTool("mcp__tracker__two", "Second") };
    var ctx = search.ToolSearchCtx{ .active_tool_set = &active, .deferred_tools = &tools, .io = io };
    const tool = search.toolWithCtx(&ctx);
    var cancel: ai.stream.Cancel = .{};
    var result = tool.execute(&tool, allocator, io, "search", "{\"query\":\"select:mcp__tracker__one,mcp__tracker__two\"}", &cancel, .{}) catch |err| {
        try testing.expectEqual(@as(usize, 0), active.loadedNames().len);
        return err;
    };
    defer result.deinit(allocator);
    try testing.expect(!result.is_error);
    try testing.expectEqual(@as(usize, 2), active.loadedNames().len);
}

test "tool_search rolls back selection on allocation failure" {
    var threaded = franky.test_helpers.threadedIo();
    defer threaded.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, runSelectionWithFailingAllocator, .{threaded.io()});
}

test "tool_search selects multiple exact names in requested order" {
    var threaded = franky.test_helpers.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    var active = at.ActiveToolSet.init(testing.allocator);
    defer active.deinit();
    // Registry order is deliberately reversed to test activation order.
    const first = "mcp__atlassian__getAccessibleAtlassianResources";
    const second = "mcp__atlassian__searchJiraIssuesUsingJql";
    const tools = [_]at.AgentTool{ deferredTool(second, "Jira search"), deferredTool(first, "Get resources") };
    var ctx = search.ToolSearchCtx{ .active_tool_set = &active, .deferred_tools = &tools, .io = io };
    const tool = search.toolWithCtx(&ctx);
    var result = try run(&tool, io, "{\"query\":\"select:mcp__atlassian__getAccessibleAtlassianResources,mcp__atlassian__searchJiraIssuesUsingJql\"}");
    defer result.deinit(testing.allocator);
    try testing.expect(!result.is_error);
    try testing.expect(active.contains(io, first));
    try testing.expect(active.contains(io, second));
    try testing.expectEqual(@as(usize, 2), active.loadedNames().len);
    try testing.expectEqualStrings(first, active.loadedNames()[0]);
    try testing.expectEqualStrings(second, active.loadedNames()[1]);
    try testing.expect(std.mem.indexOf(u8, resultText(result), "Loaded: mcp__atlassian__getAccessibleAtlassianResources") != null);
    try testing.expect(std.mem.indexOf(u8, resultText(result), "Loaded: mcp__atlassian__searchJiraIssuesUsingJql") != null);
    const details = try std.json.parseFromSlice(std.json.Value, testing.allocator, result.details_json.?, .{});
    defer details.deinit();
    const loaded = details.value.object.get("loaded").?.array.items;
    try testing.expectEqual(@as(usize, 2), loaded.len);
    try testing.expectEqualStrings(first, loaded[0].object.get("name").?.string);
    try testing.expectEqualStrings(second, loaded[1].object.get("name").?.string);
}

test "tool_search reports unknown names and repeated selections" {
    var threaded = franky.test_helpers.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    var active = at.ActiveToolSet.init(testing.allocator);
    defer active.deinit();
    const tools = [_]at.AgentTool{deferredTool("mcp__tracker__get", "Get \"ticket\"")};
    var ctx = search.ToolSearchCtx{ .active_tool_set = &active, .deferred_tools = &tools, .io = io };
    const tool = search.toolWithCtx(&ctx);
    var result = try run(&tool, io, "{\"query\":\"select: mcp__tracker__get, missing, mcp__tracker__get\"}");
    defer result.deinit(testing.allocator);
    try testing.expect(!result.is_error);
    try testing.expectEqual(@as(usize, 1), active.loadedNames().len);
    try testing.expect(std.mem.indexOf(u8, resultText(result), "Unknown deferred tool: missing") != null);
    try testing.expect(std.mem.indexOf(u8, resultText(result), "Already loaded: mcp__tracker__get") != null);
    const details = try std.json.parseFromSlice(std.json.Value, testing.allocator, result.details_json.?, .{});
    defer details.deinit();
    try testing.expectEqualStrings("missing", details.value.object.get("unknown").?.array.items[0].string);
    try testing.expectEqualStrings("already_loaded", details.value.object.get("loaded").?.array.items[1].object.get("status").?.string);
    try testing.expectEqualStrings("Get \"ticket\"", details.value.object.get("loaded").?.array.items[0].object.get("description").?.string);
}

test "tool_search keyword search ranks tools by all matching terms" {
    var threaded = franky.test_helpers.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    var active = at.ActiveToolSet.init(testing.allocator);
    defer active.deinit();
    const tools = [_]at.AgentTool{
        deferredTool("mcp__tracker__weak", "ticket"),
        deferredTool("mcp__tracker__best", "ticket update priority"),
        deferredTool("mcp__tracker__medium", "ticket update"),
    };
    var ctx = search.ToolSearchCtx{ .active_tool_set = &active, .deferred_tools = &tools, .io = io };
    const tool = search.toolWithCtx(&ctx);
    var result = try run(&tool, io, "{\"query\":\"ticket update priority\"}");
    defer result.deinit(testing.allocator);
    try testing.expect(!result.is_error);
    try testing.expect(active.contains(io, "mcp__tracker__best"));
}

test "tool_search scoped search filters before applying result limit" {
    var threaded = franky.test_helpers.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    var active = at.ActiveToolSet.init(testing.allocator);
    defer active.deinit();
    const tools = [_]at.AgentTool{
        deferredTool("mcp__github__one", "ticket"),
        deferredTool("mcp__github__two", "ticket"),
        deferredTool("mcp__github__three", "ticket"),
        deferredTool("mcp__github__four", "ticket"),
        deferredTool("mcp__github__five", "ticket"),
        deferredTool("mcp__jira__get", "ticket"),
    };
    var ctx = search.ToolSearchCtx{ .active_tool_set = &active, .deferred_tools = &tools, .io = io };
    const tool = search.toolWithCtx(&ctx);
    var result = try run(&tool, io, "{\"query\":\"+jira ticket\"}");
    defer result.deinit(testing.allocator);
    try testing.expect(!result.is_error);
    try testing.expect(active.contains(io, "mcp__jira__get"));
}

test "tool_search exact selection validates empty, unknown and escaped names" {
    var threaded = franky.test_helpers.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    var active = at.ActiveToolSet.init(testing.allocator);
    defer active.deinit();
    const tools = [_]at.AgentTool{deferredTool("mcp__tracker__get", "Get")};
    var ctx = search.ToolSearchCtx{ .active_tool_set = &active, .deferred_tools = &tools, .io = io };
    const tool = search.toolWithCtx(&ctx);
    for ([_][]const u8{
        "{\"query\":\"select:\"}",
        "{\"query\":\"select:mcp__tracker__get,\"}",
        "{\"query\":\"select:,mcp__tracker__get\"}",
        "{\"query\":\"select:missing\"}",
        "{\"query\":123}",
        "{invalid}",
    }) |args| {
        var invalid = try run(&tool, io, args);
        defer invalid.deinit(testing.allocator);
        try testing.expect(invalid.is_error);
        try testing.expectEqual(@as(usize, 0), active.loadedNames().len);
    }
    // Escaped JSON must be decoded, not searched as literal backslash bytes.
    var escaped = try run(&tool, io, "{\"query\":\"select:mcp__tracker__g\\u0065t\"}");
    defer escaped.deinit(testing.allocator);
    try testing.expect(!escaped.is_error);
    try testing.expect(active.contains(io, "mcp__tracker__get"));
}
