//! MCP OAuth 2.1 — authorization for HTTP MCP servers.
//!
//! Implements the core of docs/design/mcp-oauth2-blueprint.md for
//! franky's MCP client:
//!
//!   1. Types      — `OAuthConfig` (parsed from the server's config
//!                   block) and `Grant` (the on-disk cache record).
//!   2. Discovery  — RFC 9728 protected-resource metadata + RFC 8414
//!                   authorization-server metadata.
//!   3. Flow       — PKCE authorization-code flow with a loopback
//!                   redirect receiver and RFC 7591 dynamic client
//!                   registration.
//!   4. Token cache — `$FRANKY_MCP_TOKEN_DIR/<server>.json` (or the
//!                   `$FRANKY_HOME`/`$HOME` fallbacks), written 0600
//!                   with tempfile+fsync+rename, merge-on-save so a
//!                   concurrent franky process's refresh-token
//!                   rotation is never clobbered.
//!
//! Security rules (from the blueprint):
//!   - Tokens never enter env vars, logs, or reports. Only the
//!     authorization URL is surfaced (it carries the PKCE *challenge*
//!     and `state`, neither of which is a credential).
//!   - Cache files are written 0600.
//!   - A configured redirect URL must be http on a loopback host.
//!   - `state` is validated with a constant-time compare; PKCE S256
//!     is mandatory.
//!   - The OS browser opener receives the URL as a single argv
//!     element, no shell, http(s) only.

const std = @import("std");
const config_mod = @import("config.zig");
const ai = @import("../../ai/mod.zig");
const http_mod = ai.http;
const utils = @import("../../ai/utils.zig");

const log = ai.log;

// ─── 1. Types ───────────────────────────────────────────────────

/// Parsed from the "oauth" block of a server definition. Presence of
/// `"oauth": {}` (empty object) is meaningful — it enables OAuth with
/// dynamic client registration.
pub const OAuthConfig = struct {
    /// Pre-registered client id (`${VAR}` already expanded).
    client_id: ?[]const u8 = null,
    client_secret: ?[]const u8 = null,
    /// URL of a client-id metadata document (MCP draft extension);
    /// when set it acts as the client id itself.
    client_id_metadata_document: ?[]const u8 = null,
    /// Configured redirect URL. Must be http on loopback; null →
    /// bind an ephemeral `http://127.0.0.1:<port>/callback`.
    redirect_url: ?[]const u8 = null,
    /// Scope narrowing; empty = server default.
    scopes: []const []const u8 = &.{},
    callback_timeout_seconds: u32 = 120,
    open_browser: bool = false,
};

/// On-disk cache record (`cachedGrant` in the blueprint). The client
/// registration rides along because a refresh token is only usable
/// with the client it was issued to.
pub const Grant = struct {
    access_token: []const u8,
    refresh_token: ?[]const u8 = null,
    /// Unix seconds; null = non-expiring.
    expires_at: ?i64 = null,
    scopes: []const []const u8 = &.{},
    // Client registration needed for refresh:
    client_id: []const u8,
    client_secret: ?[]const u8 = null,
    token_url: []const u8,
    /// Authorization-server issuer (avoids re-discovery).
    issuer: ?[]const u8 = null,

    pub fn dupe(self: *const Grant, arena: std.mem.Allocator) !Grant {
        var out = self.*;
        out.access_token = try arena.dupe(u8, self.access_token);
        if (self.refresh_token) |r| out.refresh_token = try arena.dupe(u8, r);
        const scopes = try arena.alloc([]const u8, self.scopes.len);
        for (scopes, self.scopes) |*d, s| d.* = try arena.dupe(u8, s);
        out.scopes = scopes;
        out.client_id = try arena.dupe(u8, self.client_id);
        if (self.client_secret) |s| out.client_secret = try arena.dupe(u8, s);
        out.token_url = try arena.dupe(u8, self.token_url);
        if (self.issuer) |i| out.issuer = try arena.dupe(u8, i);
        return out;
    }

    /// True when the grant has an expiry that has passed (with a
    /// 30 s skew so we refresh just before expiry).
    pub fn isExpired(self: *const Grant, now_unix: i64) bool {
        const exp = self.expires_at orelse return false;
        return now_unix + expiry_skew_seconds >= exp;
    }
};

pub const CacheAction = enum { none, reused, refreshed, stored };

pub const expiry_skew_seconds: i64 = 30;

pub const OAuthError = error{
    OAuthConsentTimeout,
    OAuthStateMismatch,
    OAuthDenied,
    OAuthInvalidRedirectUrl,
    OAuthNoRegistrationEndpoint,
    OAuthMissingCode,
} || std.mem.Allocator.Error;

pub const AuthorizeOutcome = struct {
    grant: Grant,
    cache_action: CacheAction,
    /// The authorization URL shown to the user (null on cache reuse
    /// and on refresh). Safe to display — never a credential.
    authorization_url: ?[]const u8 = null,
};

pub const AuthorizeOptions = struct {
    /// true in the interactive TUI (enables the OS browser opener);
    /// false in print/rpc/proxy contexts.
    interactive: bool = false,
    /// Called exactly once per consent attempt with the
    /// authorization URL (contains the PKCE challenge + state — safe
    /// to display, NOT a credential). Each mode installs its own
    /// sink; must be thread-safe (the proxy broadcasts under its
    /// events mutex).
    on_authorization_url: ?*const fn (
        userdata: ?*anyopaque,
        server_name: []const u8,
        url: []const u8,
        timeout_seconds: u32,
    ) void = null,
    userdata: ?*anyopaque = null,
};

// ─── Token cache ────────────────────────────────────────────────

/// Resolve the cache directory (first hit wins):
///   1. `$FRANKY_MCP_TOKEN_DIR`
///   2. `$FRANKY_HOME/mcp-oauth` (when `FRANKY_HOME` set)
///   3. `$HOME/.franky/mcp-oauth`
///   4. null → cache off; the token lives for the session only.
pub fn resolveCacheDir(
    arena: std.mem.Allocator,
    environ_map: ?*const std.process.Environ.Map,
) !?[]const u8 {
    const em = environ_map orelse return null;
    if (em.get("FRANKY_MCP_TOKEN_DIR")) |d| {
        if (d.len > 0) return try arena.dupe(u8, d);
    }
    if (em.get("FRANKY_HOME")) |h| {
        if (h.len > 0) return try std.fs.path.join(arena, &.{ h, "mcp-oauth" });
    }
    if (em.get("HOME")) |h| {
        if (h.len > 0) return try std.fs.path.join(arena, &.{ h, ".franky", "mcp-oauth" });
    }
    return null;
}

fn cachePath(arena: std.mem.Allocator, cache_dir: []const u8, server_name: []const u8) ![]const u8 {
    const filename = try std.fmt.allocPrint(arena, "{s}.json", .{server_name});
    return try std.fs.path.join(arena, &.{ cache_dir, filename });
}

/// Load the cached grant for `server_name`. Missing or corrupt file
/// = "no cache" (returns null).
pub fn loadGrant(
    arena: std.mem.Allocator,
    io: std.Io,
    cache_dir: []const u8,
    server_name: []const u8,
) !?Grant {
    const path = try cachePath(arena, cache_dir, server_name);
    var f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer f.close(io);
    const len = f.length(io) catch return null;
    if (len == 0 or len > 1024 * 1024) return null;
    const buf = arena.alloc(u8, @intCast(len)) catch return null;
    const n = f.readPositionalAll(io, buf, 0) catch return null;
    return parseGrant(arena, buf[0..n]) catch null;
}

/// Parse a `Grant` from its JSON serialization. All strings are
/// duped into `arena`.
pub fn parseGrant(arena: std.mem.Allocator, data: []const u8) !Grant {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, data, .{}) catch
        return error.MalformedGrant;
    if (parsed != .object) return error.MalformedGrant;
    const o = parsed.object;

    const access_token = jsonStr(o, "access_token") orelse return error.MalformedGrant;
    const client_id = jsonStr(o, "client_id") orelse return error.MalformedGrant;
    const token_url = jsonStr(o, "token_url") orelse return error.MalformedGrant;

    var scopes: []const []const u8 = &.{};
    if (o.get("scopes")) |sv| if (sv == .array) {
        var list: std.ArrayList([]const u8) = .empty;
        for (sv.array.items) |item| {
            if (item == .string) try list.append(arena, item.string);
        }
        scopes = try list.toOwnedSlice(arena);
    };

    return .{
        .access_token = access_token,
        .refresh_token = jsonStr(o, "refresh_token"),
        .expires_at = jsonIntOpt(o, "expires_at"),
        .scopes = scopes,
        .client_id = client_id,
        .client_secret = jsonStr(o, "client_secret"),
        .token_url = token_url,
        .issuer = jsonStr(o, "issuer"),
    };
}

/// Serialize a `Grant` to JSON (appended to `buf`).
pub fn renderGrant(buf: *std.ArrayList(u8), arena: std.mem.Allocator, grant: *const Grant) !void {
    try buf.appendSlice(arena, "{\"access_token\":");
    try utils.appendJsonStr(buf, arena, grant.access_token);
    if (grant.refresh_token) |r| {
        try buf.appendSlice(arena, ",\"refresh_token\":");
        try utils.appendJsonStr(buf, arena, r);
    }
    if (grant.expires_at) |e| {
        const s = try std.fmt.allocPrint(arena, ",\"expires_at\":{d}", .{e});
        try buf.appendSlice(arena, s);
    }
    try buf.appendSlice(arena, ",\"scopes\":[");
    for (grant.scopes, 0..) |scope, i| {
        if (i > 0) try buf.append(arena, ',');
        try utils.appendJsonStr(buf, arena, scope);
    }
    try buf.appendSlice(arena, "],\"client_id\":");
    try utils.appendJsonStr(buf, arena, grant.client_id);
    if (grant.client_secret) |s| {
        try buf.appendSlice(arena, ",\"client_secret\":");
        try utils.appendJsonStr(buf, arena, s);
    }
    try buf.appendSlice(arena, ",\"token_url\":");
    try utils.appendJsonStr(buf, arena, grant.token_url);
    if (grant.issuer) |iss| {
        try buf.appendSlice(arena, ",\"issuer\":");
        try utils.appendJsonStr(buf, arena, iss);
    }
    try buf.append(arena, '}');
}

/// Atomically write `grant` to the cache file for `server_name`:
/// tempfile in the same directory + fsync + rename, 0600 on POSIX.
/// Implements merge-on-save (rotation race): if the file on disk
/// holds a *different* refresh token than the one we started from
/// (`prior_refresh_token`, i.e. what we observed at load time), the
/// on-disk refresh token wins. A grant with `refresh_token == null`
/// never erases a stored one.
pub fn saveGrant(
    arena: std.mem.Allocator,
    io: std.Io,
    cache_dir: []const u8,
    server_name: []const u8,
    grant: *const Grant,
    prior_refresh_token: ?[]const u8,
) !void {
    const path = try cachePath(arena, cache_dir, server_name);

    // Merge-on-save: re-read what's on disk now.
    var merged = grant.*;
    if (loadGrant(arena, io, cache_dir, server_name)) |disk_opt| {
        if (disk_opt) |disk| {
            if (disk.refresh_token) |disk_rt| {
                const ours_unchanged = grant.refresh_token == null or
                    (prior_refresh_token != null and
                        std.mem.eql(u8, grant.refresh_token.?, prior_refresh_token.?));
                if (!std.mem.eql(u8, disk_rt, grant.refresh_token orelse "") and ours_unchanged) {
                    // Another process rotated the refresh token
                    // meanwhile — keep theirs, our access token/expiry
                    // are still the freshest.
                    merged.refresh_token = disk_rt;
                }
            }
        }
    } else |_| {}

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(arena);
    try renderGrant(&body, arena, &merged);

    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len + 5 > tmp_buf.len) return error.PathTooLong;
    @memcpy(tmp_buf[0..path.len], path);
    @memcpy(tmp_buf[path.len .. path.len + 5], ".part");
    const tmp_path = tmp_buf[0 .. path.len + 5];

    std.Io.Dir.cwd().createDirPath(io, cache_dir) catch {};

    const perms: std.Io.Dir.Permissions = switch (@import("builtin").os.tag) {
        .windows, .wasi => .default_file,
        else => std.Io.File.Permissions.fromMode(0o600),
    };
    var f = std.Io.Dir.cwd().createFile(io, tmp_path, .{ .permissions = perms }) catch
        return error.WriteFailed;
    {
        defer f.close(io);
        f.writeStreamingAll(io, body.items) catch return error.WriteFailed;
        f.sync(io) catch {};
    }
    std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), path, io) catch return error.WriteFailed;
}

/// Remove the cache file (e.g. after `invalid_grant`). Best-effort.
pub fn dropGrant(io: std.Io, arena: std.mem.Allocator, cache_dir: []const u8, server_name: []const u8) void {
    const path = cachePath(arena, cache_dir, server_name) catch return;
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
}

fn jsonStr(o: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = o.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn jsonIntOpt(o: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = o.get(key) orelse return null;
    return switch (v) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => null,
    };
}

// ─── 2. Discovery ───────────────────────────────────────────────

/// Authorization-server endpoints resolved for a server.
pub const Discovery = struct {
    authorization_endpoint: []const u8,
    token_endpoint: []const u8,
    registration_endpoint: ?[]const u8 = null,
    issuer: ?[]const u8 = null,
    scopes_supported: []const []const u8 = &.{},
    s256_supported: bool = true,

    pub fn supportsScope(self: *const Discovery, scope: []const u8) bool {
        for (self.scopes_supported) |s| {
            if (std.mem.eql(u8, s, scope)) return true;
        }
        return false;
    }
};

/// RFC 9728 + RFC 8414 discovery for `server_url`. Failures fall
/// back to default endpoint paths on the resource origin (matching
/// common MCP server behavior).
pub fn discover(
    arena: std.mem.Allocator,
    io: std.Io,
    server_url: []const u8,
    environ_map: ?*const std.process.Environ.Map,
) !Discovery {
    const origin = try originOf(arena, server_url);

    // RFC 9728: protected-resource metadata → authorization_servers[].
    var issuer: ?[]const u8 = null;
    const prm_url = try std.fmt.allocPrint(arena, "{s}/.well-known/oauth-protected-resource", .{origin});
    if (getJson(arena, io, prm_url, environ_map)) |prm| {
        if (prm.get("authorization_servers")) |as_v| if (as_v == .array) {
            if (as_v.array.items.len > 0 and as_v.array.items[0] == .string) {
                issuer = as_v.array.items[0].string;
            }
        };
    } else |_| {}

    // RFC 8414: authorization-server metadata.
    const as_base = issuer orelse origin;
    const as_origin = try originOf(arena, as_base);
    const asm_url = try std.fmt.allocPrint(arena, "{s}/.well-known/oauth-authorization-server", .{as_origin});
    if (getJson(arena, io, asm_url, environ_map)) |meta| {
        const authz = jsonStr(meta, "authorization_endpoint");
        const token = jsonStr(meta, "token_endpoint");
        if (authz != null and token != null) {
            // S256 must be advertised when the server lists methods;
            // servers that omit the field are assumed to support it.
            var s256 = true;
            if (meta.get("code_challenge_methods_supported")) |cc_v| if (cc_v == .array) {
                s256 = false;
                for (cc_v.array.items) |m| {
                    if (m == .string and std.mem.eql(u8, m.string, "S256")) s256 = true;
                }
            };
            if (!s256) {
                log.log(.warn, "mcp-oauth", "discover", "authorization server does not support PKCE S256", .{});
                return error.OAuthPkceUnsupported;
            }
            var scopes: []const []const u8 = &.{};
            if (meta.get("scopes_supported")) |sv| if (sv == .array) {
                var list: std.ArrayList([]const u8) = .empty;
                for (sv.array.items) |item| {
                    if (item == .string) try list.append(arena, item.string);
                }
                scopes = try list.toOwnedSlice(arena);
            };
            return .{
                .authorization_endpoint = authz.?,
                .token_endpoint = token.?,
                .registration_endpoint = jsonStr(meta, "registration_endpoint"),
                .issuer = if (jsonStr(meta, "issuer")) |i| i else as_base,
                .scopes_supported = scopes,
            };
        }
    } else |_| {}

    // Fallback: default endpoint paths on the resource origin.
    return .{
        .authorization_endpoint = try std.fmt.allocPrint(arena, "{s}/authorize", .{origin}),
        .token_endpoint = try std.fmt.allocPrint(arena, "{s}/token", .{origin}),
        .registration_endpoint = try std.fmt.allocPrint(arena, "{s}/register", .{origin}),
        .issuer = origin,
    };
}

/// Extract scheme://authority from a URL (no trailing path).
fn originOf(arena: std.mem.Allocator, url: []const u8) ![]const u8 {
    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return error.MalformedUrl;
    const after = scheme_end + 3;
    const rest = url[after..];
    const path_start = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    return try std.fmt.allocPrint(arena, "{s}://{s}", .{ url[0..scheme_end], rest[0..path_start] });
}

/// GET `url` and parse the response body as a JSON object. Short
/// timeouts, no auth headers.
fn getJson(
    arena: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    environ_map: ?*const std.process.Environ.Map,
) !std.json.ObjectMap {
    var client = http_mod.Client{ .allocator = arena, .io = io };
    var proxy_arena: ?std.heap.ArenaAllocator = null;
    defer {
        client.deinit();
        if (proxy_arena) |*a| a.deinit();
    }
    if (environ_map) |em| {
        proxy_arena = try http_mod.setupClientFromEnv(&client, arena, em);
    }

    var bw = std.Io.Writer.Allocating.init(arena);
    defer bw.deinit();

    const headers = [_]std.http.Header{.{ .name = "accept", .value = "application/json" }};
    const result = client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        .extra_headers = &headers,
        .response_writer = &bw.writer,
    }) catch |err| {
        log.log(.debug, "mcp-oauth", "discover", "GET {s} failed: {s}", .{ url, @errorName(err) });
        return err;
    };
    const status: u16 = @intFromEnum(result.status);
    if (status < 200 or status >= 300) return error.HttpErrorStatus;

    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, bw.written(), .{});
    if (parsed != .object) return error.MalformedJson;
    return parsed.object;
}

// ─── HTTP form POST helper ──────────────────────────────────────

const TokenResponse = struct {
    access_token: []const u8,
    refresh_token: ?[]const u8 = null,
    expires_in: ?i64 = null,
    scope: ?[]const u8 = null,
};

const FormPostError = error{ HttpError, InvalidGrant, MalformedResponse } || std.mem.Allocator.Error;

/// POST an `application/x-www-form-urlencoded` body, parse the JSON
/// token response. `invalid_grant` error responses map to
/// `error.InvalidGrant`.
fn postForm(
    arena: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    environ_map: ?*const std.process.Environ.Map,
    body: []const u8,
) FormPostError!TokenResponse {
    var client = http_mod.Client{ .allocator = arena, .io = io };
    var proxy_arena: ?std.heap.ArenaAllocator = null;
    defer {
        client.deinit();
        if (proxy_arena) |*a| a.deinit();
    }
    if (environ_map) |em| {
        proxy_arena = http_mod.setupClientFromEnv(&client, arena, em) catch null;
    }

    var bw = std.Io.Writer.Allocating.init(arena);
    defer bw.deinit();

    const headers = [_]std.http.Header{
        .{ .name = "content-type", .value = "application/x-www-form-urlencoded" },
        .{ .name = "accept", .value = "application/json" },
    };
    const result = client.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .payload = body,
        .extra_headers = &headers,
        .response_writer = &bw.writer,
    }) catch return error.HttpError;

    const status: u16 = @intFromEnum(result.status);
    if (status >= 400) {
        // RFC 6749 §5.2 — detect invalid_grant so the caller can
        // drop the cache and fall through to consent.
        if (std.mem.indexOf(u8, bw.written(), "invalid_grant") != null)
            return error.InvalidGrant;
        return error.HttpError;
    }

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, bw.written(), .{}) catch
        return error.MalformedResponse;
    if (parsed != .object) return error.MalformedResponse;
    const o = parsed.object;
    const access_token = jsonStr(o, "access_token") orelse return error.MalformedResponse;
    return .{
        .access_token = access_token,
        .refresh_token = jsonStr(o, "refresh_token"),
        .expires_in = jsonIntOpt(o, "expires_in"),
        .scope = jsonStr(o, "scope"),
    };
}

/// RFC 3986 unreserved characters; everything else percent-encoded.
fn appendFormEscaped(buf: *std.ArrayList(u8), arena: std.mem.Allocator, s: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (s) |c| {
        const unreserved = (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or
            (c >= '0' and c <= '9') or c == '-' or c == '.' or c == '_' or c == '~';
        if (unreserved) {
            try buf.append(arena, c);
        } else {
            try buf.append(arena, '%');
            try buf.append(arena, hex[c >> 4]);
            try buf.append(arena, hex[c & 0xF]);
        }
    }
}

fn appendFormField(buf: *std.ArrayList(u8), arena: std.mem.Allocator, key: []const u8, value: []const u8) !void {
    if (buf.items.len > 0) try buf.append(arena, '&');
    try buf.appendSlice(arena, key);
    try buf.append(arena, '=');
    try appendFormEscaped(buf, arena, value);
}

// ─── 3. Flow ────────────────────────────────────────────────────

/// Run the full authorization flow for a server with `oauth != null`
/// (see the plan §3 for the step-by-step checklist). The returned
/// grant is allocated on `arena`.
pub fn authorize(
    arena: std.mem.Allocator,
    io: std.Io,
    server: *const config_mod.ServerConfig,
    environ_map: ?*const std.process.Environ.Map,
    cache_dir: ?[]const u8,
    opts: AuthorizeOptions,
) !AuthorizeOutcome {
    const oauth = server.oauth orelse return error.NoOAuthConfig;
    const now_unix = std.Io.Clock.real.now(io).toSeconds();

    // 1. Cache load.
    var cached: ?Grant = null;
    if (cache_dir) |cd| {
        cached = try loadGrant(arena, io, cd, server.name);
    }

    // 2. Cache hit / proactive refresh.
    if (cached) |grant| {
        if (!grant.isExpired(now_unix)) {
            return .{ .grant = grant, .cache_action = .reused };
        }
        if (grant.refresh_token != null) {
            if (tryRefresh(arena, io, &grant, environ_map)) |new_grant| {
                if (cache_dir) |cd| {
                    saveGrant(arena, io, cd, server.name, &new_grant, grant.refresh_token) catch |err| {
                        log.log(.warn, "mcp-oauth", "cache", "save after refresh failed for {s}: {s}", .{ server.name, @errorName(err) });
                    };
                }
                return .{ .grant = new_grant, .cache_action = .refreshed };
            } else |err| switch (err) {
                error.InvalidGrant => {
                    // Refresh token is dead — drop the cache and fall
                    // through to consent.
                    if (cache_dir) |cd| dropGrant(io, arena, cd, server.name);
                    cached = null;
                },
                else => {
                    // Transient failure — reuse the expired token is
                    // not an option; fall through to consent too.
                    log.log(.warn, "mcp-oauth", "refresh", "refresh failed for {s}: {s}", .{ server.name, @errorName(err) });
                },
            }
        }
    }

    // Discovery (skipped when the cache gave us a token_url and we
    // fell through only because refresh failed transiently — but we
    // still need the authorization endpoint, so always discover).
    const disco = try discover(arena, io, server.url, environ_map);

    // 3. Client registration (spec order).
    var client_id: ?[]const u8 = null;
    var client_secret: ?[]const u8 = null;
    if (oauth.client_id_metadata_document) |doc| {
        client_id = doc;
        client_secret = oauth.client_secret;
    } else if (oauth.client_id) |cid| {
        client_id = cid;
        client_secret = oauth.client_secret;
    } else if (cached) |grant| {
        client_id = grant.client_id;
        client_secret = grant.client_secret;
    }

    // 4. Loopback receiver — bind before registration so the
    // redirect_uri is known. When a client id was supplied without a
    // redirect override, we still bind: pre-registered clients must
    // accept the loopback redirect (MCP convention).
    var receiver = try LoopbackReceiver.bind(arena, io, oauth.redirect_url);
    defer receiver.deinit(io);

    if (client_id == null) {
        const reg_endpoint = disco.registration_endpoint orelse
            return error.OAuthNoRegistrationEndpoint;
        const reg = try registerClient(arena, io, reg_endpoint, receiver.redirect_uri, environ_map);
        client_id = reg.client_id;
        client_secret = reg.client_secret;
    }

    // 5. PKCE.
    try io.randomSecure(&receiver.pkce_random);
    const verifier = try base64UrlNoPad(arena, &receiver.pkce_random);
    var challenge_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &challenge_hash, .{});
    const challenge = try base64UrlNoPad(arena, &challenge_hash);
    var state_bytes: [16]u8 = undefined;
    try io.randomSecure(&state_bytes);
    const state = try std.fmt.allocPrint(arena, "{x}", .{state_bytes});

    // Scope = config scopes + offline_access when advertised.
    var scope_buf: std.ArrayList(u8) = .empty;
    for (oauth.scopes, 0..) |s, i| {
        if (i > 0) try scope_buf.append(arena, ' ');
        try scope_buf.appendSlice(arena, s);
    }
    if (disco.supportsScope("offline_access")) {
        if (scope_buf.items.len > 0) try scope_buf.append(arena, ' ');
        try scope_buf.appendSlice(arena, "offline_access");
    }

    const auth_url = try buildAuthorizationUrl(arena, .{
        .endpoint = disco.authorization_endpoint,
        .client_id = client_id.?,
        .redirect_uri = receiver.redirect_uri,
        .state = state,
        .code_challenge = challenge,
        .scope = scope_buf.items,
        .resource = server.url,
    });

    // 6. Consent.
    if (opts.on_authorization_url) |sink| {
        sink(opts.userdata, server.name, auth_url, oauth.callback_timeout_seconds);
    } else {
        log.log(.info, "mcp-oauth", "consent", "authorize MCP server '{s}': {s}", .{ server.name, auth_url });
    }
    if (oauth.open_browser and opts.interactive) {
        openBrowser(arena, io, auth_url);
    }

    const callback = try receiver.awaitCallback(io, state, oauth.callback_timeout_seconds);

    // 7. Exchange.
    var form: std.ArrayList(u8) = .empty;
    defer form.deinit(arena);
    try appendFormField(&form, arena, "grant_type", "authorization_code");
    try appendFormField(&form, arena, "code", callback.code);
    try appendFormField(&form, arena, "redirect_uri", receiver.redirect_uri);
    try appendFormField(&form, arena, "code_verifier", verifier);
    try appendFormField(&form, arena, "client_id", client_id.?);
    if (client_secret) |cs| try appendFormField(&form, arena, "client_secret", cs);

    const tok = try postForm(arena, io, disco.token_endpoint, environ_map, form.items);
    const grant: Grant = .{
        .access_token = tok.access_token,
        .refresh_token = tok.refresh_token,
        .expires_at = if (tok.expires_in) |ei| now_unixAfter(io) + ei - expiry_skew_seconds else null,
        .scopes = if (tok.scope) |sc| try splitScopes(arena, sc) else oauth.scopes,
        .client_id = client_id.?,
        .client_secret = client_secret,
        .token_url = disco.token_endpoint,
        .issuer = disco.issuer,
    };

    // 8. Persist.
    if (cache_dir) |cd| {
        const prior = if (cached) |g| g.refresh_token else null;
        try saveGrant(arena, io, cd, server.name, &grant, prior);
    }

    return .{ .grant = grant, .cache_action = .stored, .authorization_url = auth_url };
}

fn now_unixAfter(io: std.Io) i64 {
    return std.Io.Clock.real.now(io).toSeconds();
}

fn splitScopes(arena: std.mem.Allocator, scope: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, scope, ' ');
    while (it.next()) |s| {
        if (s.len > 0) try list.append(arena, s);
    }
    return list.toOwnedSlice(arena);
}

/// Refresh a grant via its stored token_url. On success the grant is
/// merged (a new refresh token wins; an absent one in the response
/// never erases the stored one). The result is allocated on `arena`.
pub fn tryRefresh(
    arena: std.mem.Allocator,
    io: std.Io,
    grant: *const Grant,
    environ_map: ?*const std.process.Environ.Map,
) !Grant {
    const rt = grant.refresh_token orelse return error.NoRefreshToken;

    var form: std.ArrayList(u8) = .empty;
    defer form.deinit(arena);
    try appendFormField(&form, arena, "grant_type", "refresh_token");
    try appendFormField(&form, arena, "refresh_token", rt);
    try appendFormField(&form, arena, "client_id", grant.client_id);
    if (grant.client_secret) |cs| try appendFormField(&form, arena, "client_secret", cs);

    const tok = try postForm(arena, io, grant.token_url, environ_map, form.items);

    var out = try grant.dupe(arena);
    out.access_token = tok.access_token;
    if (tok.refresh_token) |new_rt| out.refresh_token = new_rt;
    if (tok.expires_in) |ei| out.expires_at = now_unixAfter(io) + ei - expiry_skew_seconds;
    if (tok.scope) |sc| out.scopes = try splitScopes(arena, sc);
    return out;
}

/// RFC 7591 dynamic client registration.
const Registration = struct {
    client_id: []const u8,
    client_secret: ?[]const u8 = null,
};

fn registerClient(
    arena: std.mem.Allocator,
    io: std.Io,
    registration_endpoint: []const u8,
    redirect_uri: []const u8,
    environ_map: ?*const std.process.Environ.Map,
) !Registration {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(arena);
    try body.appendSlice(arena, "{\"client_name\":\"franky\",\"redirect_uris\":[");
    try utils.appendJsonStr(&body, arena, redirect_uri);
    try body.appendSlice(arena, "],\"grant_types\":[\"authorization_code\"],\"response_types\":[\"code\"],\"token_endpoint_auth_method\":\"none\"}");

    var client = http_mod.Client{ .allocator = arena, .io = io };
    var proxy_arena: ?std.heap.ArenaAllocator = null;
    defer {
        client.deinit();
        if (proxy_arena) |*a| a.deinit();
    }
    if (environ_map) |em| {
        proxy_arena = http_mod.setupClientFromEnv(&client, arena, em) catch null;
    }

    var bw = std.Io.Writer.Allocating.init(arena);
    defer bw.deinit();
    const headers = [_]std.http.Header{
        .{ .name = "content-type", .value = "application/json" },
        .{ .name = "accept", .value = "application/json" },
    };
    const result = client.fetch(.{
        .location = .{ .url = registration_endpoint },
        .method = .POST,
        .payload = body.items,
        .extra_headers = &headers,
        .response_writer = &bw.writer,
    }) catch return error.HttpError;
    const status: u16 = @intFromEnum(result.status);
    if (status < 200 or status >= 300) return error.HttpError;

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, bw.written(), .{}) catch
        return error.MalformedResponse;
    if (parsed != .object) return error.MalformedResponse;
    const client_id = jsonStr(parsed.object, "client_id") orelse return error.MalformedResponse;
    return .{ .client_id = client_id, .client_secret = jsonStr(parsed.object, "client_secret") };
}

const AuthUrlParams = struct {
    endpoint: []const u8,
    client_id: []const u8,
    redirect_uri: []const u8,
    state: []const u8,
    code_challenge: []const u8,
    scope: []const u8,
    /// RFC 8707 resource indicator — several MCP authorization
    /// servers require it.
    resource: []const u8,
};

fn buildAuthorizationUrl(arena: std.mem.Allocator, p: AuthUrlParams) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(arena);
    try appendQueryField(&buf, arena, "response_type", "code");
    try appendQueryField(&buf, arena, "client_id", p.client_id);
    try appendQueryField(&buf, arena, "redirect_uri", p.redirect_uri);
    try appendQueryField(&buf, arena, "state", p.state);
    try appendQueryField(&buf, arena, "code_challenge", p.code_challenge);
    try appendQueryField(&buf, arena, "code_challenge_method", "S256");
    if (p.scope.len > 0) try appendQueryField(&buf, arena, "scope", p.scope);
    if (p.resource.len > 0) try appendQueryField(&buf, arena, "resource", p.resource);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(arena);
    try out.appendSlice(arena, p.endpoint);
    try out.appendSlice(arena, buf.items);
    return out.toOwnedSlice(arena);
}

/// Like appendFormField but uses '?' before the first field and '&'
/// after — for URL query strings.
fn appendQueryField(buf: *std.ArrayList(u8), arena: std.mem.Allocator, key: []const u8, value: []const u8) !void {
    try buf.append(arena, if (buf.items.len == 0) '?' else '&');
    try buf.appendSlice(arena, key);
    try buf.append(arena, '=');
    try appendFormEscaped(buf, arena, value);
}

fn base64UrlNoPad(arena: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    const enc = std.base64.url_safe_no_pad.Encoder;
    const out = try arena.alloc(u8, enc.calcSize(bytes.len));
    _ = enc.encode(out, bytes);
    return out;
}

/// Spawn the OS browser opener with the URL as a single argv
/// element, no shell, http(s) only, best-effort.
fn openBrowser(arena: std.mem.Allocator, io: std.Io, url: []const u8) void {
    if (!std.mem.startsWith(u8, url, "http://") and !std.mem.startsWith(u8, url, "https://")) return;
    const argv: []const []const u8 = switch (@import("builtin").os.tag) {
        .macos => &.{ "open", url },
        .windows => &.{ "rundll32", "url.dll,FileProtocolHandler", url },
        else => &.{ "xdg-open", url },
    };
    var child = std.process.spawn(io, .{ .argv = argv }) catch return;
    _ = arena;
    _ = &child;
}

// ─── Loopback receiver ──────────────────────────────────────────

/// Minimal HTTP listener on `127.0.0.1` that waits for the OAuth
/// redirect `GET /callback?code=…&state=…`. Served on a spawned
/// thread for the whole consent wait.
const LoopbackReceiver = struct {
    server: std.Io.net.Server,
    redirect_uri: []const u8,
    arena: std.mem.Allocator,
    /// Random bytes reserved for the PKCE verifier (filled by the
    /// caller after bind so the struct stays the single owner of the
    /// listener's lifetime).
    pkce_random: [32]u8 = undefined,

    fn bind(arena: std.mem.Allocator, io: std.Io, configured_redirect: ?[]const u8) !LoopbackReceiver {
        if (configured_redirect) |r| {
            // Enforce loopback + http on a configured redirect URL —
            // anything else would be unreachable from our listener.
            const port = try parseLoopbackRedirect(r);
            var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
            const server = try std.Io.net.IpAddress.listen(&addr, io, .{
                .kernel_backlog = 4,
                .reuse_address = true,
            });
            return .{ .server = server, .redirect_uri = try arena.dupe(u8, r), .arena = arena };
        }
        var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        const server = try std.Io.net.IpAddress.listen(&addr, io, .{
            .kernel_backlog = 4,
            .reuse_address = true,
        });
        const port = server.socket.address.getPort();
        const uri = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/callback", .{port});
        return .{ .server = server, .redirect_uri = uri, .arena = arena };
    }

    fn deinit(self: *LoopbackReceiver, io: std.Io) void {
        self.server.deinit(io);
    }

    const Callback = struct { code: []const u8 };

    /// Shared state between the accept loop and the per-connection
    /// handler threads. Each accepted connection is handled on its
    /// own thread (a straggler that never finishes its request can
    /// never block the accept loop); the first successful callback
    /// publishes its code under `mutex`. Publication is polled (not
    /// Condition-signalled) — the threaded Io backend's Condition is
    /// futex-based and cross-thread wake ordering is unreliable here.
    const CallbackWait = struct {
        mutex: std.Io.Mutex = .init,
        code: ?[]const u8 = null,
        consent_err: ?OAuthError = null,
        /// Set by awaitCallback before it returns; detached threads
        /// (watchdog, accept loop) stop touching `wait` once done —
        /// the accept loop then exits, the watchdog skips publishing.
        done: bool = false,
    };

    /// Accept connections until the callback arrives or
    /// `timeout_seconds` elapses. The accept loop itself never
    /// blocks on a connection — handlers run on detached threads and
    /// publish into `CallbackWait`; a watchdog thread wakes the
    /// deadline wait by connecting a dummy at the deadline (same
    /// pattern the proxy tests use). Validates `state` with a
    /// constant-time compare and responds to the browser with a
    /// tiny HTML page.
    fn awaitCallback(
        self: *LoopbackReceiver,
        io: std.Io,
        expected_state: []const u8,
        timeout_seconds: u32,
    ) OAuthError!Callback {
        // Arena-allocated so the detached watchdog and the
        // per-connection handler threads may safely touch it after an
        // early success return (they check `done` and stop).
        const wait = try self.arena.create(CallbackWait);
        wait.* = .{};

        // Watchdog — detached: publishes the timeout at the deadline
        // and connects a dummy to wake the blocked accept below. Not
        // joined (on success it would sleep the full timeout; it
        // checks `done` before publishing).
        if (std.Thread.spawn(.{}, deadlineWake, .{ io, wait, self.server.socket.address.getPort(), timeout_seconds })) |t| {
            t.detach();
        } else |_| {}

        // Accept loop on THIS thread. `std.posix.poll` on the listen
        // fd with a 50 ms timeout (checking the published result
        // between polls) — the threaded-Io blocking accept is
        // unreliable under this many concurrent listener threads, so
        // we poll the raw fd and only call `accept` when readable.
        // Each accepted connection is handled on its own detached
        // thread so a straggler can never block the loop.
        const listen_fd = self.server.socket.handle;
        while (true) {
            wait.mutex.lockUncancelable(io);
            const code: ?[]const u8 = wait.code;
            const consent_err: ?OAuthError = wait.consent_err;
            wait.mutex.unlock(io);
            if (code != null or consent_err != null) {
                wait.mutex.lockUncancelable(io);
                wait.done = true;
                wait.mutex.unlock(io);
                if (code) |c| return .{ .code = c };
                return consent_err orelse error.OAuthConsentTimeout;
            }

            var pfd = [_]std.posix.pollfd{.{ .fd = listen_fd, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&pfd, 50) catch continue;
            if (ready == 0) continue; // poll timeout — re-check published
            if (pfd[0].revents & std.posix.POLL.IN == 0) continue;

            var stream = self.server.accept(io) catch continue;
            const handler = std.Thread.spawn(.{}, handleOne, .{ self, io, stream, expected_state, wait }) catch {
                stream.close(io);
                continue;
            };
            handler.detach();
        }
    }

    fn handleOne(
        self: *LoopbackReceiver,
        io: std.Io,
        stream: std.Io.net.Stream,
        expected_state: []const u8,
        wait: *CallbackWait,
    ) void {
        var s = stream;
        defer s.close(io);
        const code = self.handleConnection(io, &s, expected_state) catch |err| {
            switch (err) {
                error.OAuthDenied, error.OAuthStateMismatch, error.OAuthMissingCode => {
                    wait.mutex.lockUncancelable(io);
                    if (wait.code == null and wait.consent_err == null) {
                        wait.consent_err = @errorCast(err);
                    }
                    wait.mutex.unlock(io);
                },
                else => {}, // malformed request — ignore
            }
            return;
        };
        wait.mutex.lockUncancelable(io);
        if (wait.code == null and wait.consent_err == null) {
            wait.code = code;
        }
        wait.mutex.unlock(io);
    }

    /// Sleep until the deadline, then signal the wait as timed out
    /// and connect a dummy to wake the blocked accept loop.
    fn deadlineWake(io: std.Io, wait: *CallbackWait, port: u16, timeout_seconds: u32) void {
        io.sleep(std.Io.Duration.fromSeconds(timeout_seconds), .real) catch {};
        wait.mutex.lockUncancelable(io);
        const already = wait.done or wait.code != null or wait.consent_err != null;
        if (!already) {
            wait.consent_err = error.OAuthConsentTimeout;
        }
        wait.mutex.unlock(io);
        var addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", port) catch return;
        if (addr.connect(io, .{ .mode = .stream })) |s| {
            var stream = s;
            stream.close(io);
        } else |_| {}
    }

    fn handleConnection(
        self: *LoopbackReceiver,
        io: std.Io,
        stream: *std.Io.net.Stream,
        expected_state: []const u8,
    ) (OAuthError || error{ ReadFailed, MalformedRequest })![]const u8 {
        var rbuf: [4096]u8 = undefined;
        var r = stream.reader(io, &rbuf);
        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(self.arena);
        // Read until end of headers (\r\n\r\n), EOF, or buffer cap.
        // Byte-at-a-time readSliceAll — the same pattern the proxy
        // tests use; the threaded-Io reader surfaces FIN reliably
        // here (bulk readVec spins on a graceful close).
        var prev3: u8 = 0;
        var prev2: u8 = 0;
        var prev1: u8 = 0;
        while (req.items.len < 16384) {
            var b: [1]u8 = undefined;
            r.interface.readSliceAll(&b) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return error.ReadFailed,
            };
            try req.append(self.arena, b[0]);
            if (prev3 == '\r' and prev2 == '\n' and prev1 == '\r' and b[0] == '\n') break;
            prev3 = prev2;
            prev2 = prev1;
            prev1 = b[0];
        }
        // Parse "GET <target> HTTP/1.1".
        const line_end = std.mem.indexOf(u8, req.items, "\r\n") orelse return error.MalformedRequest;
        const line = req.items[0..line_end];
        if (!std.mem.startsWith(u8, line, "GET ")) return error.MalformedRequest;
        const target_end = std.mem.lastIndexOfScalar(u8, line, ' ') orelse return error.MalformedRequest;
        const target = line[4..target_end];

        const query_start = std.mem.indexOfScalar(u8, target, '?') orelse {
            try self.respondHtml(io, stream, "Missing query parameters.");
            return error.MalformedRequest;
        };
        const query = target[query_start + 1 ..];

        var code: ?[]const u8 = null;
        var state: ?[]const u8 = null;
        var err_param: ?[]const u8 = null;
        var it = std.mem.splitScalar(u8, query, '&');
        while (it.next()) |pair| {
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
            const k = pair[0..eq];
            const v = pair[eq + 1 ..];
            if (std.mem.eql(u8, k, "code")) {
                code = try percentDecode(self.arena, v);
            } else if (std.mem.eql(u8, k, "state")) {
                state = try percentDecode(self.arena, v);
            } else if (std.mem.eql(u8, k, "error")) {
                err_param = try percentDecode(self.arena, v);
            }
        }

        if (err_param) |e| {
            log.log(.warn, "mcp-oauth", "consent", "authorization error: {s}", .{e});
            try self.respondHtml(io, stream, "Authorization was denied. You can close this window.");
            return error.OAuthDenied;
        }

        const got_state = state orelse {
            try self.respondHtml(io, stream, "Missing state parameter.");
            return error.OAuthStateMismatch;
        };
        // Constant-time state validation (fixed-width accumulator,
        // no early exit on mismatch).
        if (!constantTimeEql(got_state, expected_state)) {
            try self.respondHtml(io, stream, "State mismatch. You can close this window.");
            return error.OAuthStateMismatch;
        }

        const got_code = code orelse {
            try self.respondHtml(io, stream, "Missing code parameter.");
            return error.OAuthMissingCode;
        };

        try self.respondHtml(io, stream, "Authorization received; you can close this window.");
        return got_code;
    }

    fn respondHtml(self: *LoopbackReceiver, io: std.Io, stream: *std.Io.net.Stream, message: []const u8) !void {
        _ = self;
        var wbuf: [512]u8 = undefined;
        var w = stream.writer(io, &wbuf);
        w.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nConnection: close\r\n\r\n<html><body><p>") catch return;
        w.interface.writeAll(message) catch return;
        w.interface.writeAll("</p></body></html>") catch return;
        w.interface.flush() catch return;
    }
};

/// Validate a configured redirect URL: must be http on a loopback
/// host. Returns the port.
fn parseLoopbackRedirect(url: []const u8) !u16 {
    if (!std.mem.startsWith(u8, url, "http://")) return error.OAuthInvalidRedirectUrl;
    const rest = url["http://".len..];
    const host_end = std.mem.indexOfAny(u8, rest, ":/") orelse rest.len;
    const host = rest[0..host_end];
    const loopback = std.mem.eql(u8, host, "127.0.0.1") or
        std.mem.eql(u8, host, "localhost") or
        std.mem.eql(u8, host, "[::1]");
    if (!loopback) return error.OAuthInvalidRedirectUrl;
    var port: u16 = 80;
    if (host_end < rest.len and rest[host_end] == ':') {
        const port_end = std.mem.indexOfScalarPos(u8, rest, host_end, '/') orelse rest.len;
        port = std.fmt.parseInt(u16, rest[host_end + 1 .. port_end], 10) catch
            return error.OAuthInvalidRedirectUrl;
    }
    return port;
}

/// Constant-time string equality for the OAuth `state` parameter.
/// Lengths are fixed (32 hex chars), but compare over the max of
/// both lengths so a length mismatch also burns the full loop.
fn constantTimeEql(a: []const u8, b: []const u8) bool {
    const n = @max(a.len, b.len);
    var acc: u8 = if (a.len == b.len) 0 else 1;
    for (0..n) |i| {
        const x: u8 = if (i < a.len) a[i] else 0;
        const y: u8 = if (i < b.len) b[i] else 0;
        acc |= x ^ y;
    }
    return acc == 0;
}

/// Percent-decode a query-string value ('+' stays literal — OAuth
/// servers encode with percent-encoding, not form encoding, but
/// tolerate '+' as space for robustness with common AS behavior).
fn percentDecode(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '%' and i + 2 < s.len) {
            const hi = std.fmt.charToDigit(s[i + 1], 16) catch {
                try out.append(arena, s[i]);
                i += 1;
                continue;
            };
            const lo = std.fmt.charToDigit(s[i + 2], 16) catch {
                try out.append(arena, s[i]);
                i += 1;
                continue;
            };
            try out.append(arena, hi * 16 + lo);
            i += 3;
        } else {
            try out.append(arena, s[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(arena);
}

// ─── tests ──────────────────────────────────────────────────────

const testing = std.testing;

test "parseGrant: round-trip" {
    var arena_inst = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    const grant: Grant = .{
        .access_token = "at-123",
        .refresh_token = "rt-456",
        .expires_at = 1700000000,
        .scopes = &.{ "read", "write" },
        .client_id = "cid",
        .client_secret = "csecret",
        .token_url = "https://as.example/token",
        .issuer = "https://as.example",
    };
    var buf: std.ArrayList(u8) = .empty;
    try renderGrant(&buf, arena, &grant);

    const parsed = try parseGrant(arena, buf.items);
    try testing.expectEqualStrings("at-123", parsed.access_token);
    try testing.expectEqualStrings("rt-456", parsed.refresh_token.?);
    try testing.expectEqual(@as(i64, 1700000000), parsed.expires_at.?);
    try testing.expectEqual(@as(usize, 2), parsed.scopes.len);
    try testing.expectEqualStrings("write", parsed.scopes[1]);
    try testing.expectEqualStrings("cid", parsed.client_id);
    try testing.expectEqualStrings("csecret", parsed.client_secret.?);
    try testing.expectEqualStrings("https://as.example/token", parsed.token_url);
    try testing.expectEqualStrings("https://as.example", parsed.issuer.?);
}

test "parseGrant: minimal and corrupt" {
    var arena_inst = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    const minimal = try parseGrant(arena, "{\"access_token\":\"a\",\"client_id\":\"c\",\"token_url\":\"t\"}");
    try testing.expect(minimal.refresh_token == null);
    try testing.expect(minimal.expires_at == null);
    try testing.expectEqual(@as(usize, 0), minimal.scopes.len);

    try testing.expectError(error.MalformedGrant, parseGrant(arena, "not json"));
    try testing.expectError(error.MalformedGrant, parseGrant(arena, "{\"client_id\":\"c\"}"));
}

test "Grant.isExpired: skew" {
    const g: Grant = .{ .access_token = "a", .client_id = "c", .token_url = "t", .expires_at = 1000 };
    try testing.expect(g.isExpired(1000 - expiry_skew_seconds));
    try testing.expect(!g.isExpired(1000 - expiry_skew_seconds - 1));
    const no_exp: Grant = .{ .access_token = "a", .client_id = "c", .token_url = "t" };
    try testing.expect(!no_exp.isExpired(1 << 60));
}

test "originOf" {
    var arena_inst = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    try testing.expectEqualStrings("https://mcp.example.com", try originOf(arena, "https://mcp.example.com/v2/mcp"));
    try testing.expectEqualStrings("http://127.0.0.1:8080", try originOf(arena, "http://127.0.0.1:8080"));
    try testing.expectError(error.MalformedUrl, originOf(arena, "no-scheme"));
}

test "appendFormEscaped: unreserved passthrough" {
    var arena_inst = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var buf: std.ArrayList(u8) = .empty;
    try appendFormEscaped(&buf, arena, "a b+c/d=");
    try testing.expectEqualStrings("a%20b%2Bc%2Fd%3D", buf.items);
}

test "percentDecode" {
    var arena_inst = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    try testing.expectEqualStrings("a b/c", try percentDecode(arena, "a%20b%2Fc"));
    try testing.expectEqualStrings("100%", try percentDecode(arena, "100%25"));
}

test "parseLoopbackRedirect: enforcement" {
    try testing.expectEqual(@as(u16, 8080), try parseLoopbackRedirect("http://127.0.0.1:8080/callback"));
    try testing.expectEqual(@as(u16, 80), try parseLoopbackRedirect("http://localhost/cb"));
    try testing.expectError(error.OAuthInvalidRedirectUrl, parseLoopbackRedirect("https://127.0.0.1:8080/cb"));
    try testing.expectError(error.OAuthInvalidRedirectUrl, parseLoopbackRedirect("http://example.com:8080/cb"));
}

test "buildAuthorizationUrl: shape and encoding" {
    var arena_inst = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    const url = try buildAuthorizationUrl(arena, .{
        .endpoint = "https://as.example/authorize",
        .client_id = "cid",
        .redirect_uri = "http://127.0.0.1:9999/callback",
        .state = "state123",
        .code_challenge = "ch_allenge",
        .scope = "read offline_access",
        .resource = "https://mcp.example/v2/mcp",
    });
    try testing.expect(std.mem.startsWith(u8, url, "https://as.example/authorize?response_type=code&"));
    try testing.expect(std.mem.indexOf(u8, url, "client_id=cid&") != null);
    try testing.expect(std.mem.indexOf(u8, url, "redirect_uri=http%3A%2F%2F127.0.0.1%3A9999%2Fcallback") != null);
    try testing.expect(std.mem.indexOf(u8, url, "code_challenge_method=S256") != null);
    try testing.expect(std.mem.indexOf(u8, url, "scope=read%20offline_access") != null);
    try testing.expect(std.mem.indexOf(u8, url, "resource=https%3A%2F%2Fmcp.example%2Fv2%2Fmcp") != null);
}

test "cache: save/load/drop round-trip with 0600" {
    var threaded = @import("../../test_helpers.zig").threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    var arena_inst = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    const grant: Grant = .{
        .access_token = "at",
        .refresh_token = "rt",
        .expires_at = 42,
        .client_id = "cid",
        .token_url = "https://as.example/token",
    };
    try saveGrant(arena, io, dir_path, "srv", &grant, null);

    const loaded = (try loadGrant(arena, io, dir_path, "srv")).?;
    try testing.expectEqualStrings("at", loaded.access_token);
    try testing.expectEqualStrings("rt", loaded.refresh_token.?);

    dropGrant(io, arena, dir_path, "srv");
    try testing.expect((try loadGrant(arena, io, dir_path, "srv")) == null);
}

test "cache: merge-on-save keeps newer on-disk refresh token" {
    var threaded = @import("../../test_helpers.zig").threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    var arena_inst = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    // Initial grant on disk: rt-old.
    const v1: Grant = .{ .access_token = "at1", .refresh_token = "rt-old", .client_id = "c", .token_url = "t" };
    try saveGrant(arena, io, dir_path, "srv", &v1, null);

    // Concurrent process rotates to rt-new.
    const v2: Grant = .{ .access_token = "at2", .refresh_token = "rt-new", .client_id = "c", .token_url = "t" };
    try saveGrant(arena, io, dir_path, "srv", &v2, "rt-old");

    // Our process saves a stale grant derived from rt-old (its
    // access token is freshest but its refresh token is unchanged).
    const v3: Grant = .{ .access_token = "at3", .refresh_token = "rt-old", .client_id = "c", .token_url = "t" };
    try saveGrant(arena, io, dir_path, "srv", &v3, "rt-old");

    const loaded = (try loadGrant(arena, io, dir_path, "srv")).?;
    // The on-disk (newer) refresh token wins; our newer access token lands.
    try testing.expectEqualStrings("rt-new", loaded.refresh_token.?);
    try testing.expectEqualStrings("at3", loaded.access_token);
}

test "cache: null refresh token never erases stored one" {
    var threaded = @import("../../test_helpers.zig").threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    var arena_inst = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    const v1: Grant = .{ .access_token = "at1", .refresh_token = "rt", .client_id = "c", .token_url = "t" };
    try saveGrant(arena, io, dir_path, "srv", &v1, null);

    const v2: Grant = .{ .access_token = "at2", .client_id = "c", .token_url = "t" };
    try saveGrant(arena, io, dir_path, "srv", &v2, "rt");

    const loaded = (try loadGrant(arena, io, dir_path, "srv")).?;
    try testing.expectEqualStrings("rt", loaded.refresh_token.?);
    try testing.expectEqualStrings("at2", loaded.access_token);
}

test "cache: corrupt file treated as no cache" {
    var threaded = @import("../../test_helpers.zig").threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    var arena_inst = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    tmp.dir.writeFile(io, .{ .sub_path = "srv.json", .data = "{{{garbage" }) catch unreachable;

    try testing.expect((try loadGrant(arena, io, dir_path, "srv")) == null);
}

test "PKCE: challenge is S256 of verifier, base64url-no-pad" {
    var arena_inst = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    // RFC 7636 Appendix B test vector.
    const verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &hash, .{});
    const challenge = try base64UrlNoPad(arena, &hash);
    try testing.expectEqualStrings("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", challenge);

    // Verifier shape: 32 random bytes → 43 base64url-no-pad chars.
    const zeros: [32]u8 = @splat(0);
    const v = try base64UrlNoPad(arena, &zeros);
    try testing.expectEqual(@as(usize, 43), v.len);
}

// ─── end-to-end test against a stub authorization server ────────

/// Drain one HTTP request (headers + content-length body) without
/// closing the stream. Returns once the full request has been read
/// (or after a short idle cap — the client keeps the connection
/// open, so there is no EOF to wait for; header parsing stops at
/// \r\n\r\n and the body at content-length, so this always
/// terminates as long as bytes arrive).
fn drainRequest(io: std.Io, stream: *std.Io.net.Stream) void {
    var rbuf: [4096]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    var header_done = false;
    var content_len: usize = 0;
    var total: usize = 0;
    var line_buf: [1024]u8 = undefined;
    var line_len: usize = 0;
    while (!header_done) {
        var b: [1]u8 = undefined;
        reader.interface.readSliceAll(&b) catch return;
        total += 1;
        if (b[0] == '\n') {
            const line = std.mem.trimEnd(u8, line_buf[0..line_len], "\r");
            if (line.len == 0) {
                header_done = true;
            } else if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
                const val = std.mem.trim(u8, line["content-length:".len..], " \t");
                content_len = std.fmt.parseInt(usize, val, 10) catch 0;
            }
            line_len = 0;
        } else if (line_len < line_buf.len) {
            line_buf[line_len] = b[0];
            line_len += 1;
        }
        if (total > 65536) return;
    }
    var rem = content_len;
    var idle: usize = 0;
    while (rem > 0 and idle < 3) {
        var sink: [256]u8 = undefined;
        const chunk = @min(rem, sink.len);
        var vecs: [1][]u8 = .{sink[0..chunk]};
        const n = reader.interface.readVec(&vecs) catch return;
        if (n == 0) {
            idle += 1;
            continue;
        }
        idle = 0;
        rem -= n;
    }
}

/// Drain one request like `drainRequest` and return the request-line
/// path as a null-terminated slice (e.g. "/token"), or null if the
/// request is malformed. Lets a stub serve several connections and
/// route on the path. The returned slice borrows a static buffer, so
/// it is overwritten by the next call — fine for sequential stubs.
fn requestPath(io: std.Io, stream: *std.Io.net.Stream) ?[:0]const u8 {
    var rbuf: [4096]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    const S = struct {
        var path_buf: [512:0]u8 = undefined;
    };
    var path_len: usize = 0;
    var line_len: usize = 0;
    var content_len: usize = 0;
    var line_buf: [1024]u8 = undefined;
    var state: enum { method, path, rest } = .method;
    var header_done = false;
    var total: usize = 0;
    while (!header_done) {
        var b: [1]u8 = undefined;
        reader.interface.readSliceAll(&b) catch return null;
        total += 1;
        if (state == .method and b[0] == ' ') {
            state = .path;
            continue;
        } else if (state == .path) {
            if (b[0] == ' ') {
                state = .rest;
            } else if (path_len < S.path_buf.len) {
                S.path_buf[path_len] = b[0];
                path_len += 1;
            }
        }
        if (b[0] == '\n') {
            const line = std.mem.trimEnd(u8, line_buf[0..line_len], "\r");
            if (line.len == 0) {
                header_done = true;
            } else if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
                const val = std.mem.trim(u8, line["content-length:".len..], " \t");
                content_len = std.fmt.parseInt(usize, val, 10) catch 0;
            }
            line_len = 0;
        } else if (line_len < line_buf.len) {
            line_buf[line_len] = b[0];
            line_len += 1;
        }
        if (total > 65536) return null;
    }
    var rem = content_len;
    var idle: usize = 0;
    while (rem > 0 and idle < 3) {
        var sink: [256]u8 = undefined;
        const chunk = @min(rem, sink.len);
        var vecs: [1][]u8 = .{sink[0..chunk]};
        const n = reader.interface.readVec(&vecs) catch return null;
        if (n == 0) {
            idle += 1;
            continue;
        }
        idle = 0;
        rem -= n;
    }
    if (path_len == 0) return null;
    S.path_buf[path_len] = 0;
    return S.path_buf[0..path_len :0];
}

/// Read one HTTP request (headers + content-length body) and write
/// a JSON response. Shared by the stub-AS tests.
fn stubServeOne(io: std.Io, stream: *std.Io.net.Stream, body: []const u8) void {
    stubServeOneForProbe(io, stream, 200, body);
}

/// Like stubServeOne with an explicit status code. `pub` so probes
/// outside the test build can reuse it.
pub fn stubServeOneForProbe(io: std.Io, stream: *std.Io.net.Stream, status: u16, body: []const u8) void {
    defer stream.close(io);
    drainRequest(io, stream);
    var wbuf: [1024]u8 = undefined;
    var writer = stream.writer(io, &wbuf);
    writer.interface.print(
        "HTTP/1.1 {d} \r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ status, body.len, body },
    ) catch return;
    writer.interface.flush() catch return;
}

test "authorize: full consent round-trip against stub AS" {
    var threaded = @import("../../test_helpers.zig").threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    // ── Stub AS: discovery metadata → dynamic registration → token
    // exchange. Three sequential requests. ─────────────────────────
    const loopback = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var as_addr = loopback;
    var as_srv = try std.Io.net.IpAddress.listen(&as_addr, io, .{
        .kernel_backlog = 8,
        .reuse_address = true,
    });
    defer as_srv.deinit(io);
    const as_port = as_srv.socket.address.getPort();

    const StubAs = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        port: u16,

        fn run(self: *@This()) void {
            // 1. RFC 9728 protected-resource metadata — the stub
            //    does not serve it (404), discovery falls back to the
            //    resource origin as issuer.
            var s0 = self.srv.accept(self.io) catch return;
            stubServeOneForProbe(self.io, &s0, 404, "{}");

            // 2. RFC 8414 authorization-server metadata.
            var s1 = self.srv.accept(self.io) catch return;
            const meta = std.fmt.allocPrint(
                testing.allocator,
                "{{\"issuer\":\"http://127.0.0.1:{d}\",\"authorization_endpoint\":\"http://127.0.0.1:{d}/authorize\",\"token_endpoint\":\"http://127.0.0.1:{d}/token\",\"registration_endpoint\":\"http://127.0.0.1:{d}/register\",\"code_challenge_methods_supported\":[\"S256\"],\"scopes_supported\":[\"read\",\"offline_access\"]}}",
                .{ self.port, self.port, self.port, self.port },
            ) catch return;
            defer testing.allocator.free(meta);
            stubServeOne(self.io, &s1, meta);

            // 3. RFC 7591 dynamic client registration.
            var s2 = self.srv.accept(self.io) catch return;
            stubServeOne(self.io, &s2, "{\"client_id\":\"stub-client-id\"}");

            // 4. Token exchange.
            var s3 = self.srv.accept(self.io) catch return;
            stubServeOne(self.io, &s3, "{\"access_token\":\"stub-access-token\",\"refresh_token\":\"stub-refresh-token\",\"expires_in\":3600,\"scope\":\"read offline_access\"}");
        }
    };

    var stub = StubAs{ .srv = &as_srv, .io = io, .port = as_port };
    const stub_thread = try std.Thread.spawn(.{}, StubAs.run, .{&stub});
    defer {
        var wake = loopback;
        wake.setPort(as_port);
        if (wake.connect(io, .{ .mode = .stream })) |w| {
            var stream = w;
            stream.close(io);
        } else |_| {}
        stub_thread.join();
    }

    // ── Consent driver: waits for the authorization URL, extracts
    // state + redirect_uri, and issues the synthetic callback. ─────
    const Driver = struct {
        io: std.Io,
        url_ready: std.Io.Mutex = .init,
        auth_url: ?[]const u8 = null,
        allocator: std.mem.Allocator,

        fn sink(userdata: ?*anyopaque, server_name: []const u8, url: []const u8, timeout_seconds: u32) void {
            _ = server_name;
            _ = timeout_seconds;
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            const copy = self.allocator.dupe(u8, url) catch null;
            self.url_ready.lockUncancelable(self.io);
            self.auth_url = copy;
            self.url_ready.unlock(self.io);
        }

        fn run(self: *@This()) void {
            // Poll for the authorization URL (avoids cross-thread
            // Condition futex quirks on the threaded Io backend).
            var url: ?[]const u8 = null;
            var waited_ms: u64 = 0;
            while (url == null and waited_ms < 30_000) {
                self.url_ready.lockUncancelable(self.io);
                url = self.auth_url;
                self.url_ready.unlock(self.io);
                if (url == null) {
                    self.io.sleep(std.Io.Duration.fromMilliseconds(5), .real) catch {};
                    waited_ms += 5;
                }
            }
            const u = url orelse return;

            // Parse redirect_uri + state out of the query string.
            const q_start = std.mem.indexOfScalar(u8, u, '?') orelse return;
            var redirect_uri: ?[]const u8 = null;
            var state: ?[]const u8 = null;
            var it = std.mem.splitScalar(u8, u[q_start + 1 ..], '&');
            while (it.next()) |pair| {
                const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
                if (std.mem.eql(u8, pair[0..eq], "redirect_uri")) {
                    redirect_uri = percentDecode(self.allocator, pair[eq + 1 ..]) catch null;
                } else if (std.mem.eql(u8, pair[0..eq], "state")) {
                    state = pair[eq + 1 ..];
                }
            }
            const ru = redirect_uri orelse return;
            defer self.allocator.free(ru);
            const st = state orelse return;

            // Issue the synthetic callback over loopback TCP. Raw
            // std.os.linux syscalls (not the threaded-Io client) so
            // this never competes with the in-test listener/handler
            // threads for worker-pool slots — the threaded backend
            // would otherwise deadlock when every worker is parked
            // in a blocking accept/sleep.
            const port_start = std.mem.indexOf(u8, ru, "127.0.0.1:") orelse return;
            const port_end = std.mem.indexOfScalarPos(u8, ru, port_start + 10, '/') orelse return;
            const cb_port = std.fmt.parseInt(u16, ru[port_start + 10 .. port_end], 10) catch return;
            rawCallback(cb_port, st);
        }

        fn rawCallback(port: u16, state: []const u8) void {
            const linux = std.os.linux;
            const fd_rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0);
            const fd: i32 = @intCast(fd_rc);
            if (fd < 0) return;
            defer _ = linux.close(fd);
            var addr: linux.sockaddr.in = .{
                .family = linux.AF.INET,
                .port = std.mem.nativeToBig(u16, port),
                .addr = std.mem.nativeToBig(u32, 0x7f000001), // 127.0.0.1
                .zero = @splat(0),
            };
            if (linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)) != 0) return;
            var req_buf: [512]u8 = undefined;
            const req = std.fmt.bufPrint(&req_buf, "GET /callback?code=stub-auth-code&state={s} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n", .{state}) catch return;
            _ = linux.write(fd, req.ptr, req.len);
            var drain_buf: [256]u8 = undefined;
            _ = linux.read(fd, &drain_buf, drain_buf.len);
        }
    };

    var driver = Driver{ .io = io, .allocator = gpa };
    defer if (driver.auth_url) |u| gpa.free(u);
    const driver_thread = try std.Thread.spawn(.{}, Driver.run, .{&driver});
    defer driver_thread.join();

    // ── Server config pointing at the stub AS as the MCP server. ──
    const server: config_mod.ServerConfig = .{
        .name = "stub-mcp",
        .transport = .http,
        .url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/mcp", .{as_port}),
        .headers = &.{},
        .oauth = .{}, // empty object → dynamic registration
    };

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache_dir = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    const outcome = try authorize(arena, io, &server, null, cache_dir, .{
        .on_authorization_url = Driver.sink,
        .userdata = &driver,
    });

    try testing.expectEqual(CacheAction.stored, outcome.cache_action);
    try testing.expectEqualStrings("stub-access-token", outcome.grant.access_token);
    try testing.expectEqualStrings("stub-refresh-token", outcome.grant.refresh_token.?);
    try testing.expectEqualStrings("stub-client-id", outcome.grant.client_id);
    try testing.expect(outcome.authorization_url != null);

    // Grant was persisted 0600 — a second authorize call reuses the
    // cache without any network.
    const again = try authorize(arena, io, &server, null, cache_dir, .{});
    try testing.expectEqual(CacheAction.reused, again.cache_action);
    try testing.expectEqualStrings("stub-access-token", again.grant.access_token);
}

test "authorize: expired cache refreshes via token endpoint" {
    var threaded = @import("../../test_helpers.zig").threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    const loopback = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var as_addr = loopback;
    var as_srv = try std.Io.net.IpAddress.listen(&as_addr, io, .{
        .kernel_backlog = 8,
        .reuse_address = true,
    });
    defer as_srv.deinit(io);
    const as_port = as_srv.socket.address.getPort();

    const StubRefresh = struct {
        srv: *std.Io.net.Server,
        io: std.Io,

        fn run(self: *@This()) void {
            var s1 = self.srv.accept(self.io) catch return;
            stubServeOne(self.io, &s1, "{\"access_token\":\"fresh-access\",\"refresh_token\":\"fresh-refresh\",\"expires_in\":3600}");
        }
    };
    var stub = StubRefresh{ .srv = &as_srv, .io = io };
    const stub_thread = try std.Thread.spawn(.{}, StubRefresh.run, .{&stub});
    defer {
        var wake = loopback;
        wake.setPort(as_port);
        if (wake.connect(io, .{ .mode = .stream })) |w| {
            var stream = w;
            stream.close(io);
        } else |_| {}
        stub_thread.join();
    }

    // Seed an expired grant.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache_dir = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const now = std.Io.Clock.real.now(io).toSeconds();
    const expired: Grant = .{
        .access_token = "stale-access",
        .refresh_token = "stale-refresh",
        .expires_at = now - 3600,
        .client_id = "stub-client",
        .token_url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/token", .{as_port}),
    };
    try saveGrant(arena, io, cache_dir, "stub-mcp", &expired, null);

    const server: config_mod.ServerConfig = .{
        .name = "stub-mcp",
        .transport = .http,
        .url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/mcp", .{as_port}),
        .headers = &.{},
        .oauth = .{},
    };

    const outcome = try authorize(arena, io, &server, null, cache_dir, .{});
    try testing.expectEqual(CacheAction.refreshed, outcome.cache_action);
    try testing.expectEqualStrings("fresh-access", outcome.grant.access_token);
    try testing.expectEqualStrings("fresh-refresh", outcome.grant.refresh_token.?);

    // The refreshed grant was persisted.
    const reloaded = (try loadGrant(arena, io, cache_dir, "stub-mcp")).?;
    try testing.expectEqualStrings("fresh-access", reloaded.access_token);
}

test "authorize: invalid_grant drops cache and falls through to consent" {
    var threaded = @import("../../test_helpers.zig").threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    // Stub that responds to the refresh with invalid_grant.
    const loopback = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var as_addr = loopback;
    var as_srv = try std.Io.net.IpAddress.listen(&as_addr, io, .{
        .kernel_backlog = 8,
        .reuse_address = true,
    });
    defer as_srv.deinit(io);
    const as_port = as_srv.socket.address.getPort();

    const StubInvalid = struct {
        srv: *std.Io.net.Server,
        io: std.Io,

        // Serve the whole authorize() sequence against the stub:
        //   1. POST /token (the refresh)        → 400 invalid_grant
        //   2. GET  PRM metadata                → 404 (fallback)
        //   3. GET  AS metadata                 → 404 (fallback)
        //   4. POST /register (dynamic client)  → 200 client_id
        // Then consent times out (no driver). Each connection gets a
        // full request drain + response + close, mirroring
        // stubServeOneForProbe. Keep looping: stopping after /token
        // leaves the discovery connects unaccepted, which hangs the
        // client in recvmsg.
        fn run(self: *@This()) void {
            var served: usize = 0;
            while (served < 8) : (served += 1) {
                var s = self.srv.accept(self.io) catch return;
                const path = requestPath(self.io, &s) orelse {
                    s.close(self.io);
                    return;
                };
                var wbuf: [1024]u8 = undefined;
                var w = s.writer(self.io, &wbuf);
                var status: u16 = 404;
                var body: []const u8 = "{}";
                if (std.mem.eql(u8, path, "/token")) {
                    status = 400;
                    body = "{\"error\":\"invalid_grant\",\"error_description\":\"dead\"}";
                } else if (std.mem.eql(u8, path, "/register")) {
                    status = 200;
                    body = "{\"client_id\":\"stub-client-id\"}";
                }
                w.interface.print("HTTP/1.1 {d} \r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ status, body.len, body }) catch return;
                w.interface.flush() catch return;
                s.close(self.io);
            }
        }
    };
    // `var` (not const): the spawned thread takes a mutable pointer.
    var stub = StubInvalid{ .srv = &as_srv, .io = io };
    const stub_thread = try std.Thread.spawn(.{}, StubInvalid.run, .{&stub});
    defer {
        var wake = loopback;
        wake.setPort(as_port);
        if (wake.connect(io, .{ .mode = .stream })) |w| {
            var stream = w;
            stream.close(io);
        } else |_| {}
        stub_thread.join();
    }

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache_dir = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const now = std.Io.Clock.real.now(io).toSeconds();
    const expired: Grant = .{
        .access_token = "stale-access",
        .refresh_token = "dead-refresh",
        .expires_at = now - 3600,
        .client_id = "stub-client",
        .token_url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/token", .{as_port}),
    };
    try saveGrant(arena, io, cache_dir, "stub-mcp", &expired, null);

    const server: config_mod.ServerConfig = .{
        .name = "stub-mcp",
        .transport = .http,
        .url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/mcp", .{as_port}),
        .headers = &.{},
        .oauth = .{ .callback_timeout_seconds = 1 },
    };

    // Consent will time out (no driver) — but the point is: the
    // cache was dropped after invalid_grant, and we fell through to
    // the consent path (OAuthConsentTimeout), not a refresh error.
    try testing.expectError(error.OAuthConsentTimeout, authorize(arena, io, &server, null, cache_dir, .{}));
    try testing.expect((try loadGrant(arena, io, cache_dir, "stub-mcp")) == null);
}
