//! Read a discovered MCP skill resource on demand.
const std = @import("std");
const ct = @import("../types.zig");
const at = ct.agent.types;
const ai = ct.ai;
const mcp = @import("../mcp/client.zig");
const common = @import("common.zig");

pub fn toolWithCtx(client: *mcp.McpClient) at.AgentTool {
    return .{ .name = "mcp_read_skill", .description = "Read the full text of an MCP skill using its exact server name and URI from the MCP skill catalog.", .parameters_json = "{\"type\":\"object\",\"required\":[\"server\",\"uri\"],\"properties\":{\"server\":{\"type\":\"string\"},\"uri\":{\"type\":\"string\"}}}", .execution_mode = .sequential, .ctx = @ptrCast(client), .execute = execute };
}

fn execute(tool: *const at.AgentTool, allocator: std.mem.Allocator, io: std.Io, _: []const u8, args: []const u8, cancel: *ai.stream.Cancel, _: at.OnUpdate) anyerror!at.ToolResult {
    const client: *mcp.McpClient = @ptrCast(@alignCast(tool.ctx.?));
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), args, .{});
    if (parsed.value != .object) return common.toolError(allocator, "invalid_args", "Expected server and uri");
    const server = if (parsed.value.object.get("server")) |v| (if (v == .string) v.string else "") else "";
    const uri = if (parsed.value.object.get("uri")) |v| (if (v == .string) v.string else "") else "";
    if (server.len == 0 or uri.len == 0) return common.toolError(allocator, "invalid_args", "Expected server and uri");
    return mcp.readSkill(allocator, io, client.skills, server, uri, cancel);
}
