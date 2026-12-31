//! MCP OAuth 2.1 — authorization for HTTP MCP servers.
//!
//! Implements the core of docs/design/mcp-oauth2-blueprint.md for
//! franky's MCP client:
//!
//!   1. Types      — `OAuthConfig` (parsed from the server's config
//!                   block) and `Grant` (the on-disk cache record).
//!   2. Discovery  — RFC 9728 protected-resource metadata + RFC 8414
//!                   authorization-server metadata.
//!   3. Flow       — PKCE authorization-code flow with a loopback or
//!                   external redirect receiver and RFC 7591 dynamic
//!                   client registration.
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
//!   - The loopback receiver requires configured redirect URLs to be
//!     http on a loopback host. External receivers enforce their own
//!     redirect policy and validate callback state.
//!   - Loopback `state` is validated with a constant-time compare;
//!     PKCE S256 is mandatory.
//!   - The OS browser opener receives the URL as a single argv
//!     element, no shell, http(s) only.

const std = @import("std");
const config_mod = @import("config.zig");
const ai = @import("../../ai/mod.zig");
const http_mod = ai.http;
const jm = @import("../../ai/json_meta.zig");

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
    /// Configured redirect URL. For loopback it must be http on
    /// loopback; null binds an ephemeral 127.0.0.1 callback. External
    /// receivers interpret and validate this value themselves.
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

    /// Wire keys match the Zig field names 1:1 — no overrides needed,
    /// but the empty declaration anchors the comptime typo check.
    pub const json_meta = .{};

    pub fn jsonStringify(self: Grant, jw: anytype) !void {
        try jm.stringifyWithMeta(self, jw);
    }

    pub fn jsonParseFromValue(
        allocator: std.mem.Allocator,
        source: std.json.Value,
        options: std.json.ParseOptions,
    ) std.json.ParseFromValueError!Grant {
        _ = options;
        return jm.parseWithMeta(Grant, allocator, source);
    }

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

/// An externally hosted callback broker. It must route each callback to
/// the matching attempt, validate the state supplied to `begin` (using a
/// constant-time comparison), reject missing codes and OAuth errors, and
/// enforce its own redirect URI and timeout policies. Codes are credentials
/// and must not be logged or exposed to unrelated callers.
///
/// `redirect_uri` receives the server name and configured redirect (which
/// may be null); its result must remain valid for the authorization flow,
/// normally by allocating with the supplied allocator. `begin` registers the
/// state before the authorization URL is published; it must copy any input
/// it needs beyond the call. A failed `begin` must clean up its own partial
/// registration. After a successful `begin`, `end` is called exactly once,
/// on success or error, before `authorize` returns. `await_callback` waits
/// at most the supplied timeout and returns the validated authorization code
/// allocated with the supplied allocator (or otherwise valid for the flow).
/// The broker and userdata must remain valid for the entire `authorize` call;
/// concurrent attempts must be isolated by the broker.
pub const ExternalCallback = struct {
    userdata: ?*anyopaque,
    redirect_uri: *const fn (?*anyopaque, std.mem.Allocator, []const u8, ?[]const u8) anyerror![]const u8,
    begin: *const fn (?*anyopaque, []const u8, []const u8, u32) anyerror!void,
    await_callback: *const fn (?*anyopaque, std.mem.Allocator, std.Io, u32) anyerror![]const u8,
    end: *const fn (?*anyopaque) void,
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
    /// Null retains the standalone loopback listener behavior.
    callback: ?ExternalCallback = null,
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
/// duped into `arena`. Field-level shape mismatches are tolerated
/// (defaults kept); a non-object document or a missing required field
/// is a hard error.
pub fn parseGrant(arena: std.mem.Allocator, data: []const u8) !Grant {
    return std.json.parseFromSliceLeaky(Grant, arena, data, .{}) catch
        return error.MalformedGrant;
}

/// Serialize a `Grant` to JSON (appended to `buf`). Null optional
/// fields are omitted.
pub fn renderGrant(buf: *std.ArrayList(u8), arena: std.mem.Allocator, grant: *const Grant) !void {
    const s = try std.json.Stringify.valueAlloc(arena, grant.*, .{
        .emit_null_optional_fields = false,
    });
    try buf.appendSlice(arena, s);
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
        return containsString(self.scopes_supported, scope);
    }
};

fn containsString(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |s| {
        if (std.mem.eql(u8, s, needle)) return true;
    }
    return false;
}

/// RFC 9728 protected-resource metadata (only the fields we use).
const ProtectedResourceMetadata = struct {
    authorization_servers: []const []const u8 = &.{},

    pub fn jsonParseFromValue(
        allocator: std.mem.Allocator,
        source: std.json.Value,
        options: std.json.ParseOptions,
    ) std.json.ParseFromValueError!ProtectedResourceMetadata {
        _ = options;
        return jm.parseWithMeta(ProtectedResourceMetadata, allocator, source);
    }
};

/// RFC 8414 authorization-server metadata (only the fields we use).
const AsMetadata = struct {
    authorization_endpoint: ?[]const u8 = null,
    token_endpoint: ?[]const u8 = null,
    registration_endpoint: ?[]const u8 = null,
    issuer: ?[]const u8 = null,
    scopes_supported: []const []const u8 = &.{},
    code_challenge_methods_supported: []const []const u8 = &.{},

    pub fn jsonParseFromValue(
        allocator: std.mem.Allocator,
        source: std.json.Value,
        options: std.json.ParseOptions,
    ) std.json.ParseFromValueError!AsMetadata {
        _ = options;
        return jm.parseWithMeta(AsMetadata, allocator, source);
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
    const suffix = server_url[origin.len..];
    const resource_path = suffix[0 .. std.mem.indexOfAny(u8, suffix, "?#") orelse suffix.len];
    for ([_][]const u8{ resource_path, "" }, 0..) |path, i| {
        if (i == 1 and resource_path.len == 0) break;
        const prm_url = try metadataUrl(arena, origin, "oauth-protected-resource", path);
        const res = fetchJson(arena, io, .GET, prm_url, null, environ_map) catch continue;
        log.log(.debug, "mcp-oauth", "discover", "protected-resource metadata: HTTP {d}", .{res.status});
        if (res.status < 200 or res.status >= 300) continue;
        const prm = parseJsonBody(ProtectedResourceMetadata, arena, res.body) catch |err| {
            log.log(.debug, "mcp-oauth", "discover", "invalid protected-resource metadata: {s}", .{@errorName(err)});
            continue;
        };
        if (prm.authorization_servers.len == 0) continue;
        issuer = prm.authorization_servers[0];
        break;
    }

    // RFC 8414 inserts the well-known segment before the issuer path.
    const as_base = issuer orelse origin;
    const as_origin = try originOf(arena, as_base);
    const asm_url = try metadataUrl(arena, as_origin, "oauth-authorization-server", std.mem.trimEnd(u8, as_base[as_origin.len..], "/"));
    if (fetchJson(arena, io, .GET, asm_url, null, environ_map)) |res| {
        log.log(.debug, "mcp-oauth", "discover", "authorization-server metadata: HTTP {d}", .{res.status});
        if (res.status >= 200 and res.status < 300) {
            if (parseJsonBody(AsMetadata, arena, res.body)) |meta| {
                try validateMetadataIssuer(as_base, meta.issuer);
                if (meta.authorization_endpoint != null and meta.token_endpoint != null) {
                    // S256 must be advertised when the server lists
                    // methods; servers that omit the field are assumed
                    // to support it.
                    const methods = meta.code_challenge_methods_supported;
                    if (methods.len > 0 and !containsString(methods, "S256")) {
                        log.log(.warn, "mcp-oauth", "discover", "authorization server does not support PKCE S256", .{});
                        return error.OAuthPkceUnsupported;
                    }
                    return .{
                        .authorization_endpoint = meta.authorization_endpoint.?,
                        .token_endpoint = meta.token_endpoint.?,
                        .registration_endpoint = meta.registration_endpoint,
                        .issuer = as_base,
                        .scopes_supported = meta.scopes_supported,
                    };
                }
            } else |err| {
                log.log(.debug, "mcp-oauth", "discover", "invalid authorization-server metadata: {s}", .{@errorName(err)});
            }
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

// RFC 8414 requires an exact issuer match before using any metadata.
fn validateMetadataIssuer(expected: []const u8, actual: ?[]const u8) !void {
    const issuer = actual orelse return error.OAuthIssuerMissing;
    if (!std.mem.eql(u8, expected, issuer)) return error.OAuthIssuerMismatch;
}

test "authorization server metadata requires an exact issuer match" {
    const expected = "https://auth.example.com/tenant";
    try validateMetadataIssuer(expected, expected);
    try std.testing.expectError(error.OAuthIssuerMissing, validateMetadataIssuer(expected, null));
    try std.testing.expectError(error.OAuthIssuerMismatch, validateMetadataIssuer(expected, "https://auth.example.com"));
    try std.testing.expectError(error.OAuthIssuerMismatch, validateMetadataIssuer(expected, "https://auth.example.com/tenant/"));
}

fn metadataUrl(arena: std.mem.Allocator, origin: []const u8, name: []const u8, path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/.well-known/{s}{s}", .{ origin, name, path });
}

/// Extract scheme://authority from a URL (no trailing path).
fn originOf(arena: std.mem.Allocator, url: []const u8) ![]const u8 {
    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return error.MalformedUrl;
    const after = scheme_end + 3;
    const rest = url[after..];
    const path_start = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    return try std.fmt.allocPrint(arena, "{s}://{s}", .{ url[0..scheme_end], rest[0..path_start] });
}

/// Shared JSON-over-HTTP plumbing for discovery, registration, and
/// token POSTs: proxy env setup, accept/content-type headers, and
/// response collection. On success returns the raw response body
/// (allocated on `arena`) and the status code; callers apply their
/// own status policy and typed JSON parsing.
const HttpJsonResult = struct { status: u16, body: []const u8 };
const oauth_http_timeout_ms = 30_000;

/// Bound the entire request, including response body reads. Cancellation is
/// cooperative through std.Io; wait for the request task to finish before
/// releasing its client, writer, or allocator.
fn fetchWithTimeout(client: *http_mod.Client, options: http_mod.Client.FetchOptions, timeout_ms: u64) !http_mod.Client.FetchResult {
    const Result = union(enum) {
        response: http_mod.Client.FetchError!http_mod.Client.FetchResult,
        timeout: std.Io.Cancelable!void,
    };
    var buffer: [2]Result = undefined;
    var select = std.Io.Select(Result).init(client.io, &buffer);
    defer select.cancelDiscard();
    try select.concurrent(.response, http_mod.Client.fetch, .{ client, options });
    try select.concurrent(.timeout, std.Io.sleep, .{ client.io, std.Io.Duration.fromMilliseconds(@intCast(timeout_ms)), .awake });
    return switch (try select.await()) {
        .response => |result| try result,
        .timeout => |result| blk: {
            try result;
            break :blk error.Timeout;
        },
    };
}

fn fetchJson(
    arena: std.mem.Allocator,
    io: std.Io,
    method: std.http.Method,
    url: []const u8,
    payload: ?[]const u8,
    environ_map: ?*const std.process.Environ.Map,
) !HttpJsonResult {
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

    const content_type: []const u8 = if (method == .GET)
        "application/json"
    else if (payload != null and std.mem.startsWith(u8, payload.?, "{"))
        "application/json"
    else
        "application/x-www-form-urlencoded";
    const headers = [_]std.http.Header{
        .{ .name = "content-type", .value = content_type },
        .{ .name = "accept", .value = "application/json" },
    };
    const result = fetchWithTimeout(&client, .{
        .location = .{ .url = url },
        .method = method,
        .payload = payload,
        .extra_headers = &headers,
        .response_writer = &bw.writer,
    }, oauth_http_timeout_ms) catch |err| {
        log.log(.debug, "mcp-oauth", "http", "{s} {s} failed: {s}", .{ @tagName(method), url, @errorName(err) });
        return err;
    };
    // Dupe before `bw.deinit()` — `written()` aliases the writer's
    // internal buffer, which deinit frees.
    return .{ .status = @backingInt(result.status), .body = try arena.dupe(u8, bw.written()) };
}

/// Parse an OAuth response, tolerating fields this client does not use.
/// Shape errors map to `error.MalformedJson`.
fn parseJsonBody(comptime T: type, arena: std.mem.Allocator, body: []const u8) !T {
    return std.json.parseFromSliceLeaky(T, arena, body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.MalformedJson,
    };
}

// ─── HTTP form POST helper ──────────────────────────────────────

/// RFC 6749 §5.1 token endpoint response (only the fields we use).
const TokenResponse = struct {
    access_token: []const u8,
    refresh_token: ?[]const u8 = null,
    expires_in: ?i64 = null,
    scope: ?[]const u8 = null,

    pub fn jsonParseFromValue(
        allocator: std.mem.Allocator,
        source: std.json.Value,
        options: std.json.ParseOptions,
    ) std.json.ParseFromValueError!TokenResponse {
        _ = options;
        return jm.parseWithMeta(TokenResponse, allocator, source);
    }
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
    phase: []const u8,
) FormPostError!TokenResponse {
    const res = fetchJson(arena, io, .POST, url, body, environ_map) catch |err| {
        log.log(.warn, "mcp-oauth", phase, "request failed: {s}", .{@errorName(err)});
        return error.HttpError;
    };
    if (res.status >= 400) {
        // RFC 6749 §5.2 — detect invalid_grant so the caller can
        // drop the cache and fall through to consent.
        if (std.mem.indexOf(u8, res.body, "invalid_grant") != null)
            return error.InvalidGrant;
        log.log(.warn, "mcp-oauth", phase, "request rejected: HTTP {d}", .{res.status});
        return error.HttpError;
    }
    return parseJsonBody(TokenResponse, arena, res.body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.MalformedResponse,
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

    // Static client secrets are an antipattern for agent identity
    // (draft-ietf-wimse-aims §7): they are long-lived bearer
    // artifacts that are not cryptographically bound to the agent.
    // The dynamic-registration path avoids them; warn when one is
    // configured explicitly so operators can move to a workload
    // identity mechanism (e.g. RFC 8705 mTLS) when available.
    if (oauth.client_secret != null) {
        log.log(.warn, "mcp-oauth", "config", "static client_secret configured for server '{s}' — prefer dynamic registration (public client + PKCE) or a workload-identity client authentication mechanism", .{server.name});
    }

    // 4. Select the redirect before registration. Without an external
    // broker, bind even for pre-registered clients (MCP convention).
    var receiver: ?LoopbackReceiver = null;
    defer if (receiver) |*r| r.deinit(io);
    const redirect_uri = if (opts.callback) |external|
        try external.redirect_uri(external.userdata, arena, server.name, oauth.redirect_url)
    else blk: {
        receiver = try LoopbackReceiver.bind(arena, io, oauth.redirect_url);
        break :blk receiver.?.redirect_uri;
    };

    if (client_id == null) {
        const reg_endpoint = disco.registration_endpoint orelse
            return error.OAuthNoRegistrationEndpoint;
        log.log(.debug, "mcp-oauth", "register", "endpoint={s}", .{reg_endpoint});
        const reg = try registerClient(arena, io, reg_endpoint, redirect_uri, environ_map);
        client_id = reg.client_id;
        client_secret = reg.client_secret;
    }

    // 5. PKCE.
    var pkce_random: [32]u8 = undefined;
    try io.randomSecure(&pkce_random);
    const verifier = try base64UrlNoPad(arena, &pkce_random);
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
        .redirect_uri = redirect_uri,
        .state = state,
        .code_challenge = challenge,
        .scope = scope_buf.items,
        .resource = server.url,
    });

    // 6. Consent. Keep cleanup in function scope, including on exchange
    // failure; do not publish the URL until the broker has registered state.
    var external_begun = false;
    defer if (external_begun) opts.callback.?.end(opts.callback.?.userdata);
    if (opts.callback) |external| {
        try external.begin(external.userdata, server.name, state, oauth.callback_timeout_seconds);
        external_begun = true;
    }
    if (opts.on_authorization_url) |sink| {
        sink(opts.userdata, server.name, auth_url, oauth.callback_timeout_seconds);
    } else {
        log.log(.info, "mcp-oauth", "consent", "authorize MCP server '{s}': {s}", .{ server.name, auth_url });
    }
    if (oauth.open_browser and opts.interactive) {
        openBrowser(arena, io, auth_url);
    }

    const code = if (opts.callback) |external|
        try external.await_callback(external.userdata, arena, io, oauth.callback_timeout_seconds)
    else
        (try receiver.?.awaitCallback(io, state, oauth.callback_timeout_seconds)).code;

    // 7. Exchange.
    var form: std.ArrayList(u8) = .empty;
    defer form.deinit(arena);
    try appendFormField(&form, arena, "grant_type", "authorization_code");
    try appendFormField(&form, arena, "code", code);
    try appendFormField(&form, arena, "redirect_uri", redirect_uri);
    try appendFormField(&form, arena, "code_verifier", verifier);
    try appendFormField(&form, arena, "client_id", client_id.?);
    if (client_secret) |cs| try appendFormField(&form, arena, "client_secret", cs);

    const tok = try postForm(arena, io, disco.token_endpoint, environ_map, form.items, "token-exchange");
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

    const tok = try postForm(arena, io, grant.token_url, environ_map, form.items, "refresh");

    var out = try grant.dupe(arena);
    out.access_token = tok.access_token;
    if (tok.refresh_token) |new_rt| out.refresh_token = new_rt;
    if (tok.expires_in) |ei| out.expires_at = now_unixAfter(io) + ei - expiry_skew_seconds;
    if (tok.scope) |sc| out.scopes = try splitScopes(arena, sc);
    return out;
}

/// RFC 7591 dynamic client registration response (only the fields
/// we use).
const Registration = struct {
    client_id: []const u8,
    client_secret: ?[]const u8 = null,

    pub fn jsonParseFromValue(
        allocator: std.mem.Allocator,
        source: std.json.Value,
        options: std.json.ParseOptions,
    ) std.json.ParseFromValueError!Registration {
        _ = options;
        return jm.parseWithMeta(Registration, allocator, source);
    }
};

fn registerClient(
    arena: std.mem.Allocator,
    io: std.Io,
    registration_endpoint: []const u8,
    redirect_uri: []const u8,
    environ_map: ?*const std.process.Environ.Map,
) !Registration {
    const body = try std.json.Stringify.valueAlloc(arena, .{
        .client_name = "franky",
        .redirect_uris = @as([]const []const u8, &.{redirect_uri}),
        .grant_types = @as([]const []const u8, &.{"authorization_code"}),
        .response_types = @as([]const []const u8, &.{"code"}),
        .token_endpoint_auth_method = "none",
    }, .{});

    const res = fetchJson(arena, io, .POST, registration_endpoint, body, environ_map) catch |err| {
        log.log(.warn, "mcp-oauth", "register", "request failed: {s}", .{@errorName(err)});
        return error.HttpError;
    };
    if (res.status < 200 or res.status >= 300) {
        log.log(.warn, "mcp-oauth", "register", "request rejected: HTTP {d}", .{res.status});
        return error.HttpError;
    }
    return parseJsonBody(Registration, arena, res.body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.MalformedResponse,
    };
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

test "OAuth well-known URLs preserve resource and issuer paths" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    try std.testing.expectEqualStrings("https://mcp.example.com/.well-known/oauth-protected-resource/v2/mcp", try metadataUrl(arena, "https://mcp.example.com", "oauth-protected-resource", "/v2/mcp"));
    try std.testing.expectEqualStrings("https://auth.example.com/.well-known/oauth-authorization-server/tenant", try metadataUrl(arena, "https://auth.example.com", "oauth-authorization-server", "/tenant"));
}

test "OAuth discovery metadata accepts extension fields" {
    var storage = std.heap.ArenaAllocator.init(testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const resource = try parseJsonBody(ProtectedResourceMetadata, arena,
        \\{"resource":"https://mcp.example.com/v2/mcp","authorization_servers":["https://auth.example.com/tenant"]}
    );
    try testing.expectEqualStrings("https://auth.example.com/tenant", resource.authorization_servers[0]);
    const server = try parseJsonBody(AsMetadata, arena,
        \\{"authorization_endpoint":"https://auth.example.com/authorize","token_endpoint":"https://auth.example.com/token","registration_endpoint":"https://auth.example.com/register","response_types_supported":["code"]}
    );
    try testing.expectEqualStrings("https://auth.example.com/register", server.registration_endpoint.?);
    try testing.expectError(error.MalformedJson, parseJsonBody(ProtectedResourceMetadata, arena,
        \\{"authorization_servers":42}
    ));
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

test "OAuth HTTP timeout cancels a stalled registration response" {
    var threaded = @import("../../test_helpers.zig").threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try addr.listen(io, .{ .kernel_backlog = 4, .reuse_address = true });
    defer server.deinit(io);
    const Stub = struct {
        fn run(srv: *std.Io.net.Server, worker_io: std.Io) void {
            var stream = srv.accept(worker_io) catch return;
            defer stream.close(worker_io);
            drainRequest(worker_io, &stream);
            worker_io.sleep(.fromMilliseconds(500), .awake) catch {};
        }
    };
    const worker = try std.Thread.spawn(.{}, Stub.run, .{ &server, io });
    defer worker.join();
    const url = try std.fmt.allocPrint(testing.allocator, "http://127.0.0.1:{d}/register", .{server.socket.address.getPort()});
    defer testing.allocator.free(url);
    var client = http_mod.Client{ .allocator = testing.allocator, .io = io };
    defer client.deinit();
    try testing.expectError(error.Timeout, fetchWithTimeout(&client, .{
        .location = .{ .url = url },
        .method = .POST,
        .payload = "{}",
    }, 100));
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
    // exchange. Four sequential requests. ──────────────────────────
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
            // 1. RFC 9728 protected-resource metadata at the MCP path.
            // Include a field the client doesn't use, as real servers do.
            const resource = std.fmt.allocPrint(testing.allocator,
                \\{{"resource":"http://127.0.0.1:{d}/mcp","authorization_servers":["http://127.0.0.1:{d}"]}}
            , .{ self.port, self.port }) catch return;
            defer testing.allocator.free(resource);
            var s0 = self.srv.accept(self.io) catch return;
            stubServeOne(self.io, &s0, resource);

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

test "authorize: external callback broker integrates with stub AS" {
    var threaded = @import("../../test_helpers.zig").threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    var arena_inst = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    const redirect = "https://proxy.example/oauth/callback?tenant=a%20b";
    const configured = "https://configured.example/callback";
    const timeout: u32 = 17;

    const Broker = struct {
        stage: enum { initial, selected, begun, published, awaited, ended } = .initial,
        state: [64]u8 = undefined,
        state_len: usize = 0,
        url: []const u8 = "",
        fail_begin: bool = false,
        fail_await: bool = false,
        expect_configured: bool = true,
        valid: bool = true,

        fn select(userdata: ?*anyopaque, alloc: std.mem.Allocator, name: []const u8, configured_uri: ?[]const u8) ![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            self.valid = self.valid and self.stage == .initial and std.mem.eql(u8, name, "external-mcp") and
                (if (self.expect_configured)
                    configured_uri != null and std.mem.eql(u8, configured_uri.?, configured)
                else
                    configured_uri == null);
            self.stage = .selected;
            return alloc.dupe(u8, redirect);
        }
        fn begin(userdata: ?*anyopaque, name: []const u8, state: []const u8, seconds: u32) !void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            self.valid = self.valid and self.stage == .selected and std.mem.eql(u8, name, "external-mcp") and
                state.len == 32 and seconds == timeout;
            if (state.len > self.state.len) return error.TestInvalidStateLength;
            @memcpy(self.state[0..state.len], state);
            self.state_len = state.len;
            if (self.fail_begin) return error.BrokerBeginFailed;
            self.stage = .begun;
        }
        fn sink(userdata: ?*anyopaque, name: []const u8, url: []const u8, seconds: u32) void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            self.valid = self.valid and self.stage == .begun and std.mem.eql(u8, name, "external-mcp") and seconds == timeout;
            self.url = url;
            self.stage = .published;
        }
        fn awaitCallback(userdata: ?*anyopaque, alloc: std.mem.Allocator, _: std.Io, seconds: u32) ![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            self.valid = self.valid and self.stage == .published and seconds == timeout;
            self.stage = .awaited;
            if (self.fail_await) return error.OAuthConsentTimeout;
            return alloc.dupe(u8, "external-code");
        }
        fn end(userdata: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            self.valid = self.valid and self.stage == .awaited;
            self.stage = .ended;
        }
        fn callback(self: *@This()) ExternalCallback {
            return .{ .userdata = self, .redirect_uri = select, .begin = begin, .await_callback = awaitCallback, .end = end };
        }
    };
    const Stub = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        port: u16,
        requests: usize,
        fail_exchange: bool,
        registration: [4096]u8 = undefined,
        registration_len: usize = 0,
        token: [4096]u8 = undefined,
        token_len: usize = 0,
        ok: bool = true,

        fn serve(self: *@This(), response: []const u8, status: u16, capture: ?[]u8) !usize {
            const stream = try self.srv.accept(self.io);
            defer stream.close(self.io);
            var rbuf: [4096]u8 = undefined;
            var reader = stream.reader(self.io, &rbuf);
            var line_buf: [2048]u8 = undefined;
            var line_len: usize = 0;
            var content_len: usize = 0;
            while (true) {
                var b: [1]u8 = undefined;
                try reader.interface.readSliceAll(&b);
                if (b[0] == '\n') {
                    const line = std.mem.trimEnd(u8, line_buf[0..line_len], "\r");
                    if (line.len == 0) break;
                    if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
                        content_len = try std.fmt.parseInt(usize, std.mem.trim(u8, line["content-length:".len..], " \t"), 10);
                    }
                    line_len = 0;
                } else {
                    if (line_len == line_buf.len) return error.TestRequestTooLarge;
                    line_buf[line_len] = b[0];
                    line_len += 1;
                }
            }
            var discard: [4096]u8 = undefined;
            const body = capture orelse &discard;
            if (content_len > body.len) return error.TestRequestTooLarge;
            try reader.interface.readSliceAll(body[0..content_len]);
            var wbuf: [2048]u8 = undefined;
            var writer = stream.writer(self.io, &wbuf);
            try writer.interface.print("HTTP/1.1 {d} \r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ status, response.len, response });
            try writer.interface.flush();
            return content_len;
        }
        fn run(self: *@This()) void {
            self.runFallible() catch {
                self.ok = false;
            };
        }
        fn runFallible(self: *@This()) !void {
            var resource_buf: [512]u8 = undefined;
            const resource = try std.fmt.bufPrint(&resource_buf, "{{\"authorization_servers\":[\"http://127.0.0.1:{d}\"]}}", .{self.port});
            _ = try self.serve(resource, 200, null);
            var meta_buf: [1024]u8 = undefined;
            const meta = try std.fmt.bufPrint(&meta_buf, "{{\"issuer\":\"http://127.0.0.1:{d}\",\"authorization_endpoint\":\"http://127.0.0.1:{d}/authorize\",\"token_endpoint\":\"http://127.0.0.1:{d}/token\",\"registration_endpoint\":\"http://127.0.0.1:{d}/register\",\"code_challenge_methods_supported\":[\"S256\"]}}", .{ self.port, self.port, self.port, self.port });
            _ = try self.serve(meta, 200, null);
            self.registration_len = try self.serve("{\"client_id\":\"external-client\"}", 200, &self.registration);
            if (self.requests == 4) {
                self.token_len = try self.serve(if (self.fail_exchange) "{\"error\":\"invalid_grant\"}" else "{\"access_token\":\"external-token\",\"refresh_token\":\"external-refresh\"}", if (self.fail_exchange) 400 else 200, &self.token);
            }
        }
    };
    const Fields = struct {
        fn get(alloc: std.mem.Allocator, encoded: []const u8, key: []const u8) ![]const u8 {
            var it = std.mem.splitScalar(u8, encoded, '&');
            while (it.next()) |pair| {
                const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
                if (std.mem.eql(u8, pair[0..eq], key)) return percentDecode(alloc, pair[eq + 1 ..]);
            }
            return error.TestMissingField;
        }
    };

    // Exercise success, begin failure, timeout, and exchange failure. The
    // broker must be ended once after successful begin, even on later errors.
    for (0..4) |scenario| {
        const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        var listen_addr = addr;
        var srv = try listen_addr.listen(io, .{ .kernel_backlog = 8, .reuse_address = true });
        defer srv.deinit(io);
        const port = srv.socket.address.getPort();
        var stub = Stub{ .srv = &srv, .io = io, .port = port, .requests = if (scenario == 0 or scenario == 3) 4 else 3, .fail_exchange = scenario == 3 };
        const worker = try std.Thread.spawn(.{}, Stub.run, .{&stub});
        var joined = false;
        defer if (!joined) {
            var wake = addr;
            wake.setPort(port);
            if (wake.connect(io, .{ .mode = .stream })) |stream| stream.close(io) else |_| {}
            worker.join();
        };
        var broker = Broker{ .fail_begin = scenario == 1, .fail_await = scenario == 2, .expect_configured = scenario != 3 };
        const server: config_mod.ServerConfig = .{
            .name = "external-mcp",
            .transport = .http,
            .url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/mcp", .{port}),
            .headers = &.{},
            .oauth = .{ .redirect_url = if (scenario == 3) null else configured, .callback_timeout_seconds = timeout },
        };
        const result = authorize(arena, io, &server, null, null, .{
            .callback = broker.callback(),
            .userdata = &broker,
            .on_authorization_url = Broker.sink,
        });
        // Wake the stub if an unexpected early failure left it in accept.
        var wake = addr;
        wake.setPort(port);
        if (wake.connect(io, .{ .mode = .stream })) |stream| stream.close(io) else |_| {}
        worker.join();
        joined = true;
        try testing.expect(stub.ok);
        try testing.expect(broker.valid);
        if (scenario == 0) {
            const outcome = try result;
            try testing.expectEqual(CacheAction.stored, outcome.cache_action);
            try testing.expectEqualStrings("external-token", outcome.grant.access_token);
            try testing.expectEqualStrings("external-refresh", outcome.grant.refresh_token.?);
            try testing.expectEqualStrings("external-client", outcome.grant.client_id);
            try testing.expectEqualStrings(broker.url, outcome.authorization_url.?);
        } else if (scenario == 1) {
            try testing.expectError(error.BrokerBeginFailed, result);
        } else if (scenario == 2) {
            try testing.expectError(error.OAuthConsentTimeout, result);
        } else {
            try testing.expectError(error.InvalidGrant, result);
        }
        try testing.expect(if (scenario == 1) broker.stage == .selected else broker.stage == .ended);
        const registration = try std.json.parseFromSliceLeaky(std.json.Value, arena, stub.registration[0..stub.registration_len], .{});
        const registered_uris = registration.object.get("redirect_uris").?.array.items;
        try testing.expectEqual(@as(usize, 1), registered_uris.len);
        try testing.expectEqualStrings(redirect, registered_uris[0].string);
        if (scenario != 1) {
            const query_start = std.mem.indexOfScalar(u8, broker.url, '?').?;
            const query = broker.url[query_start + 1 ..];
            try testing.expectEqualStrings(redirect, try Fields.get(arena, query, "redirect_uri"));
            try testing.expectEqualStrings(broker.state[0..broker.state_len], try Fields.get(arena, query, "state"));
            try testing.expectEqualStrings("S256", try Fields.get(arena, query, "code_challenge_method"));
            if (scenario == 0 or scenario == 3) {
                const form = stub.token[0..stub.token_len];
                try testing.expectEqualStrings("authorization_code", try Fields.get(arena, form, "grant_type"));
                try testing.expectEqualStrings("external-code", try Fields.get(arena, form, "code"));
                try testing.expectEqualStrings("external-client", try Fields.get(arena, form, "client_id"));
                try testing.expectEqualStrings(redirect, try Fields.get(arena, form, "redirect_uri"));
                const verifier = try Fields.get(arena, form, "code_verifier");
                var hash: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(verifier, &hash, .{});
                try testing.expectEqualStrings(try base64UrlNoPad(arena, &hash), try Fields.get(arena, query, "code_challenge"));
            }
        }
    }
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
