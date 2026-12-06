//! MCP client configuration parser.
//!
//! Parses the `mcpServers` JSON config format used by Claude Desktop,
//! Cursor, and other MCP clients. Supports env-variable substitution
//! in header values using `${VAR_NAME}` syntax.
//!
//! Config file format (each file can contain one or more servers):
//!   {
//!     "mcpServers": {
//!       "server-name": {
//!         "type": "http",
//!         "url": "https://example.com/mcp",
//!         "headers": {
//!           "Authorization": "Bearer ${API_KEY}"
//!         }
//!       }
//!     }
//!   }
//!
//! Multiple config files can be passed via --mcp-configs (comma-separated).
//! All servers from all files are merged into a single list.

const std = @import("std");
const jh = @import("json_helpers.zig");
const oauth_mod = @import("oauth.zig");
const ai = @import("../../ai/mod.zig");
const log = ai.log;

/// A single configured MCP server.
pub const ServerConfig = struct {
    /// Server name (the key in the mcpServers object).
    name: []const u8,
    /// Transport type. Currently only "http" is supported.
    transport: Transport,
    /// Server URL (for http transport).
    url: []const u8,
    /// HTTP headers to send with every request. Values may contain
    /// `${VAR}` patterns that are expanded from the environment.
    /// Owned by the arena; already env-substituted.
    headers: []const Header,
    /// Optional OAuth 2.1 configuration (the `"oauth"` block).
    /// Presence of `"oauth": {}` (empty object) is meaningful — it
    /// enables OAuth with dynamic client registration.
    oauth: ?oauth_mod.OAuthConfig = null,

    pub const Transport = enum { http, stdio };
    pub const Header = struct {
        name: []const u8,
        value: []const u8,
    };
};

/// Parse one or more MCP config files and return the merged list of
/// server configs. All string data is allocated on `arena`.
pub fn parseConfigs(
    arena: std.mem.Allocator,
    config_paths: []const []const u8,
    environ_map: *const std.process.Environ.Map,
    io: std.Io,
) ![]ServerConfig {
    var servers: std.ArrayList(ServerConfig) = .empty;
    errdefer servers.deinit(arena);

    for (config_paths) |path| {
        const trimmed = std.mem.trim(u8, path, " \t");
        if (trimmed.len == 0) continue;
        parseOneFile(arena, &servers, trimmed, environ_map, io) catch |err| {
            ai_log(io, "mcp-config", "failed to parse {s}: {s}", .{ trimmed, @errorName(err) });
            // Continue with other files rather than failing entirely.
        };
    }

    return servers.toOwnedSlice(arena);
}

fn parseOneFile(
    arena: std.mem.Allocator,
    servers: *std.ArrayList(ServerConfig),
    path: []const u8,
    environ_map: *const std.process.Environ.Map,
    io: std.Io,
) !void {
    // Read the file (Zig 0.17 std.Io API).
    var f = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| {
        ai_log(io, "mcp-config", "cannot read {s}: {s}", .{ path, @errorName(err) });
        return err;
    };
    defer f.close(io);
    const len = f.length(io) catch 4 * 1024 * 1024;
    const file_data = try arena.alloc(u8, @intCast(len));
    const n = f.readPositionalAll(io, file_data, 0) catch |err| return err;
    const data = file_data[0..n];

    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, data, .{});
    if (parsed != .object) return error.InvalidConfig;
    const root = parsed.object;

    const mcp_servers = root.get("mcpServers") orelse return error.NoMcpServers;
    if (mcp_servers != .object) return error.InvalidConfig;

    var it = mcp_servers.object.iterator();
    while (it.next()) |entry| {
        const name = try arena.dupe(u8, entry.key_ptr.*);
        const server_val = entry.value_ptr.*;
        if (server_val != .object) continue;
        const so = server_val.object;

        // Parse transport type.
        const type_str = if (so.get("type")) |t| (if (t == .string) t.string else "http") else "http";
        const transport: ServerConfig.Transport = if (std.mem.eql(u8, type_str, "stdio"))
            .stdio
        else
            .http;

        // Parse URL (required for http).
        const url = if (so.get("url")) |u| (if (u == .string) try arena.dupe(u8, u.string) else "") else "";
        if (transport == .http and url.len == 0) {
            ai_log(io, "mcp-config", "http server '{s}' has empty url, skipping", .{name});
            continue;
        }

        // Parse headers with env substitution.
        var headers: std.ArrayList(ServerConfig.Header) = .empty;
        if (so.get("headers")) |hv| if (hv == .object) {
            var hit = hv.object.iterator();
            while (hit.next()) |hentry| {
                // Sanitize header name: strip CR/LF to prevent header injection.
                const hname_raw = hentry.key_ptr.*;
                var hname_buf: std.ArrayList(u8) = .empty;
                defer hname_buf.deinit(arena);
                for (hname_raw) |c| {
                    if (c != '\r' and c != '\n') try hname_buf.append(arena, c);
                }
                const hname = try arena.dupe(u8, hname_buf.items);
                const hval_raw = if (hentry.value_ptr.* == .string) hentry.value_ptr.string else "";
                const hval = try substituteEnv(arena, hval_raw, environ_map);
                try headers.append(arena, .{ .name = hname, .value = hval });
            }
        };
        const headers_slice = try headers.toOwnedSlice(arena);

        // Parse the optional "oauth" block. Parse *presence*, not
        // non-emptiness: `"oauth": {}` enables OAuth with dynamic
        // client registration.
        var oauth_cfg: ?oauth_mod.OAuthConfig = null;
        if (so.get("oauth")) |ov| if (ov == .object) {
            oauth_cfg = try parseOAuthBlock(arena, ov.object, environ_map);
        };

        try servers.append(arena, .{
            .name = name,
            .transport = transport,
            .url = url,
            .headers = headers_slice,
            .oauth = oauth_cfg,
        });
    }
}

/// Parse the `"oauth"` object of a server definition. `client_id` /
/// `client_secret` go through the same env substitution as headers.
fn parseOAuthBlock(
    arena: std.mem.Allocator,
    o: std.json.ObjectMap,
    environ_map: *const std.process.Environ.Map,
) !oauth_mod.OAuthConfig {
    var cfg: oauth_mod.OAuthConfig = .{};

    if (o.get("client_id")) |v| if (v == .string) {
        cfg.client_id = try substituteEnv(arena, v.string, environ_map);
    };
    if (o.get("client_secret")) |v| if (v == .string) {
        cfg.client_secret = try substituteEnv(arena, v.string, environ_map);
    };
    if (o.get("client_id_metadata_document")) |v| if (v == .string) {
        cfg.client_id_metadata_document = try arena.dupe(u8, v.string);
    };
    if (o.get("redirect_url")) |v| if (v == .string) {
        cfg.redirect_url = try arena.dupe(u8, v.string);
    };
    if (o.get("scopes")) |v| if (v == .array) {
        var scopes: std.ArrayList([]const u8) = .empty;
        for (v.array.items) |item| {
            if (item == .string) try scopes.append(arena, try arena.dupe(u8, item.string));
        }
        cfg.scopes = try scopes.toOwnedSlice(arena);
    };
    if (o.get("callback_timeout_seconds")) |v| switch (v) {
        .integer => |i| if (i > 0) {
            cfg.callback_timeout_seconds = @intCast(i);
        },
        else => {},
    };
    if (o.get("open_browser")) |v| if (v == .bool) {
        cfg.open_browser = v.bool;
    };

    return cfg;
}

/// Replace `${VAR_NAME}` patterns in `s` with values from the environment.
/// Unknown variables are replaced with an empty string. Allocates on `arena`.
pub fn substituteEnv(
    arena: std.mem.Allocator,
    s: []const u8,
    environ_map: *const std.process.Environ.Map,
) ![]u8 {
    var result: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (i + 2 < s.len and s[i] == '$' and s[i + 1] == '{') {
            // Find closing '}'.
            const end = std.mem.indexOfScalarPos(u8, s, i + 2, '}') orelse {
                // No closing brace — emit literally.
                try result.append(arena, s[i]);
                i += 1;
                continue;
            };
            const var_name = s[i + 2 .. end];
            if (environ_map.get(var_name)) |raw_val| {
                // Strip CR/LF to prevent HTTP header injection.
                for (raw_val) |c| {
                    if (c != '\r' and c != '\n') try result.append(arena, c);
                }
            }
            // Unknown var → empty string (skip).
            i = end + 1;
        } else {
            try result.append(arena, s[i]);
            i += 1;
        }
    }
    return result.toOwnedSlice(arena);
}

fn ai_log(io: std.Io, scope: []const u8, comptime fmt: []const u8, args: anytype) void {
    _ = io;
    _ = scope;
    log.log(.warn, "mcp-config", "parse", fmt, args);
}

// ─── tests ──────────────────────────────────────────────────────

const testing = std.testing;

test "substituteEnv: known, unknown, identity, multiple vars" {
    const gpa = testing.allocator;
    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    try env_map.put("MY_TOKEN", "abc123");
    try env_map.put("A", "1");
    try env_map.put("B", "2");

    const Case = struct { input: []const u8, expected: []const u8 };
    const cases = [_]Case{
        .{ .input = "Bearer ${MY_TOKEN}", .expected = "Bearer abc123" },
        .{ .input = "Bearer ${UNKNOWN_VAR}", .expected = "Bearer " },
        .{ .input = "plain text", .expected = "plain text" },
        .{ .input = "${A}-${B}-${A}", .expected = "1-2-1" },
    };
    for (cases) |c| {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const result = try substituteEnv(arena.allocator(), c.input, &env_map);
        try testing.expectEqualStrings(c.expected, result);
    }
}

test "parseConfigs: oauth block parsing (full, empty, absent, env expansion)" {
    const gpa = testing.allocator;
    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    try env_map.put("MCP_CLIENT_SECRET", "s3cr3t");

    var threaded = @import("../../test_helpers.zig").threadedIo();
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const config_json =
        \\{
        \\  "mcpServers": {
        \\    "full": {
        \\      "url": "https://mcp.example.com/v2/mcp",
        \\      "oauth": {
        \\        "client_id": "franky-dev",
        \\        "client_secret": "${MCP_CLIENT_SECRET}",
        \\        "scopes": ["read", "write"],
        \\        "callback_timeout_seconds": 60,
        \\        "open_browser": true
        \\      }
        \\    },
        \\    "dynamic": {
        \\      "url": "https://mcp2.example.com/mcp",
        \\      "oauth": {}
        \\    },
        \\    "plain": {
        \\      "url": "https://mcp3.example.com/mcp"
        \\    }
        \\  }
        \\}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "mcp.json", .data = config_json });
    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/mcp.json", .{tmp.sub_path});
    defer gpa.free(path);

    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    const paths = [_][]const u8{path};
    const servers = try parseConfigs(arena, &paths, &env_map, io);
    try testing.expectEqual(@as(usize, 3), servers.len);

    // Full block: fields parsed, client_secret env-expanded.
    try testing.expectEqualStrings("full", servers[0].name);
    const full = servers[0].oauth.?;
    try testing.expectEqualStrings("franky-dev", full.client_id.?);
    try testing.expectEqualStrings("s3cr3t", full.client_secret.?);
    try testing.expectEqual(@as(usize, 2), full.scopes.len);
    try testing.expectEqual(@as(u32, 60), full.callback_timeout_seconds);
    try testing.expect(full.open_browser);

    // Empty object: oauth enabled with defaults (dynamic registration).
    try testing.expectEqualStrings("dynamic", servers[1].name);
    const dyn = servers[1].oauth.?;
    try testing.expect(dyn.client_id == null);
    try testing.expectEqual(@as(u32, 120), dyn.callback_timeout_seconds);
    try testing.expect(!dyn.open_browser);

    // Absent block: no oauth.
    try testing.expectEqualStrings("plain", servers[2].name);
    try testing.expect(servers[2].oauth == null);
}
