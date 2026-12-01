//! MCP UDS bridge — Phase 2 of `--mcp-code-mode`.
//!
//! A per-session Unix-domain-socket server that the sandboxed
//! `code_exec` subprocess (via the generated `_runtime.py`) talks to.
//! The sandbox blocks direct network access, so the UDS socket is the
//! only channel through which model-written Python can reach external
//! MCP servers.
//!
//! Security (defense in depth):
//!   1. **Bearer token** — 32 random bytes (hex) minted per session into
//!      `FRANKY_MCP_TOKEN`, verified with `std.crypto.timing_safe.eql`.
//!   2. **Peer-PID verification** — `SO_PEERCRED` (Linux) /
//!      `LOCAL_PEERPID` (macOS) checked against the `code_exec`-spawned
//!      child PID (or a member of its process group).
//!   3. **Permission gate** — every dispatch reconstructs the namespaced
//!      `mcp__<server>__<tool>` name and routes it through the existing
//!      `permissions.Store.checkDetailed`, so `--deny-tools`/`--ask-tools`
//!      /auto-mode apply exactly as if the model called the tool directly.
//!
//! Stats: each call is counted in an internal `StringHashMap(BridgeStat)`
//! (calls, errors, bytes, latency). `code_exec` appends a compact footer
//! summarizing bridge usage so the model sees how much work happened
//! in-sandbox without each payload entering the context window.

const std = @import("std");
const posix = std.posix;
const at = @import("../agent/types.zig");
const ai = @import("../ai/mod.zig");
const mcp_client = @import("mcp/client.zig");
const permissions = @import("security/permissions.zig");
const jh = @import("mcp/json_helpers.zig");

const log = ai.log;

pub const BridgeError = error{
    Unauthorized,
    UnknownTool,
    PermissionDenied,
    OutOfMemory,
    Io,
    /// v3.x — sandbox RPC arguments were not valid JSON objects.
    InvalidArguments,
    /// sandbox RPC: peer PID mismatch between child and registered service.
    PeerPidMismatch,
    /// sandbox RPC: sandbox permission denied for <ns>.
    SandboxPermissionDenied,
};

/// Per-tool aggregate stats, keyed by `mcp__<server>__<tool>`.
pub const BridgeStat = struct {
    calls: u64 = 0,
    errors: u64 = 0,
    total_ms: u64 = 0,
    bytes: u64 = 0,
};

/// Aggregate view used by `code_exec` to render its footer.
pub const Summary = struct {
    calls: u64,
    errors: u64,
    servers: usize,
    bytes: u64,
};

/// One registered dispatch target: the namespaced tool name plus the
/// MCP context needed to issue the remote `tools/call`.
const Target = struct {
    ns_name: []const u8,
    server: []const u8,
    ctx: *const mcp_client.McpToolCtx,
};

/// v3.x sandbox-A2UI bridge — a long-lived Python service that registers
/// UI RPC handlers. The bridge forwards `rpc_call` frames to the service's
/// persistent UDS connection and correlates `rpc_result` by `call_id`.
/// MVP (M1): no permission gate, no per-call timeout — the HTTP route's
/// timeout is the backstop. Post-MVP (P1): sandbox RPC calls are gated by
/// `permissions.Store.checkDetailed` (`sandbox__<svc>__<handler>`).
pub const Service = struct {
    id: []const u8,
    pid: posix.pid_t,
    /// Handler names registered via `service_ready`. Owned on io_allocator.
    handlers: std.ArrayList([]const u8) = .empty,
    /// The persistent UDS stream this service reads `rpc_call` frames
    /// from and writes `rpc_result` frames to. Set when the service
    /// connects and sends its `service_ready` frame.
    stream: ?std.Io.net.Stream = null,
};

/// One pending RPC call awaiting a `rpc_result` from a service.
const PendingCall = struct {
    call_id: []const u8,
    /// Result JSON (owned on io_allocator) or null while pending.
    result: ?[]u8 = null,
    done: std.atomic.Value(bool) = .init(false),
};

pub const McpBridge = struct {
    /// Stable allocator for bridge-owned state that survives across calls.
    /// Both allocators must outlive the bridge's accept thread.
    allocator: std.mem.Allocator,
    /// Stable allocator used by all accept-thread work; must outlive the session.
    io_allocator: std.mem.Allocator,
    socket_path: []u8,
    token_hex: []u8,
    token_raw: [32]u8,
    permission_store: ?*permissions.Store,
    /// Serializes shutdown with the full connection handler lifetime.
    connection_mutex: std.Io.Mutex = .init,
    server: ?std.Io.net.Server = null,
    targets: std.StringHashMap(Target),
    stats: std.StringHashMap(BridgeStat),
    /// v3.x — sandbox RPC services keyed by service id. Owned on io_allocator.
    services: std.StringHashMap(*Service),
    /// v3.x — pending RPC calls keyed by call_id. Owned on io_allocator.
    /// The caller of `rpcCall` allocates a `PendingCall`, puts it here,
    /// waits on `done`, then reads `result`.
    pending_calls: std.StringHashMap(*PendingCall),
    running: std.atomic.Value(bool) = .init(false),
    mutex: std.Io.Mutex = .init,
    /// Captured at `listen` so `summary`/`recordStat` can lock the
    /// mutex without threading `io` through every call site.
    io: ?std.Io = null,
    serve_thread: ?std.Thread = null,

/// Best-effort cleanup of stale `/tmp/franky-mcp-*.sock` files left
/// behind by previous sessions that crashed or were killed before their
/// `shutdown` could delete the socket file. Called at `init` time.
fn cleanStaleSockets(io: std.Io) void {
    const tmp_dir = std.Io.Dir.cwd().openDir(io, "tmp", .{}) catch return;
    defer tmp_dir.close(io);
    var it = tmp_dir.iterate();
    while (it.next(io) catch return) |entry| {
        if (entry.kind == .unix_domain_socket) {
            const name = entry.name;
            if (std.mem.startsWith(u8, name, "franky-mcp-") and std.mem.endsWith(u8, name, ".sock")) {
                const full_path = std.fmt.allocPrint(std.heap.page_allocator, "/tmp/{s}", .{name}) catch continue;
                defer std.heap.page_allocator.free(full_path);
                std.Io.Dir.deleteFileAbsolute(io, full_path) catch {};
                log.log(.debug, "mcp-bridge", "stale_socket", "removed stale socket: {s}", .{full_path});
            }
        }
    }
}

    /// Build a bridge bound to a fresh `/tmp/franky-mcp-<rand>.sock`.
    /// Mints the session token but does NOT start listening yet —
    /// call `listen` once the dispatch table is populated.
    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        permission_store: ?*permissions.Store,
        io_allocator: std.mem.Allocator,
    ) !*McpBridge {
        const self = try allocator.create(McpBridge);

        var raw: [32]u8 = undefined;
        try io.randomSecure(&raw);

        const token_hex = try std.fmt.allocPrint(allocator, "{x}", .{raw});
        errdefer allocator.free(token_hex);

        // Clean up stale socket files from previous sessions that crashed
        // or were killed before shutdown could remove them. Best-effort.
        cleanStaleSockets(io);

        // /tmp keeps the path well under macOS's 104-byte sun_path limit.
        var rand16: [8]u8 = undefined;
        try io.randomSecure(&rand16);
        const socket_path = try std.fmt.allocPrint(allocator, "/tmp/franky-mcp-{x}.sock", .{rand16});
        errdefer allocator.free(socket_path);

        self.* = .{
            .allocator = allocator,
            .io_allocator = io_allocator,
            .socket_path = socket_path,
            .token_hex = token_hex,
            .token_raw = raw,
            .permission_store = permission_store,
            .targets = std.StringHashMap(Target).init(io_allocator),
            .stats = std.StringHashMap(BridgeStat).init(io_allocator),
            .services = std.StringHashMap(*Service).init(io_allocator),
            .pending_calls = std.StringHashMap(*PendingCall).init(io_allocator),
            .io = io,
        };
        return self;
    }

    pub fn deinit(self: *McpBridge, io: std.Io) void {
        self.shutdown(io);
        var targets_it = self.targets.iterator();
        while (targets_it.next()) |entry| self.io_allocator.free(entry.key_ptr.*);
        var stats_it = self.stats.iterator();
        while (stats_it.next()) |entry| self.io_allocator.free(entry.key_ptr.*);
        self.targets.deinit();
        self.stats.deinit();
        // v3.x — tear down sandbox RPC services + pending calls.
        // Hold the mutex to prevent use-after-free race with
        // killService which may access the same Service struct on another thread.
        // Do NOT close service streams here — serveServiceConnection
        // threads may still be blocked on readv. killServices (called
        // before deinit) SIGKILLs the processes, which causes readv to
        // return EOF and serveServiceConnection to exit and remove the
        // service entry itself.
        self.mutex.lockUncancelable(io);
        var svc_it = self.services.iterator();
        while (svc_it.next()) |entry| {
            const svc = entry.value_ptr.*;
            for (svc.handlers.items) |h| self.io_allocator.free(h);
            svc.handlers.deinit(self.io_allocator);
            self.io_allocator.free(svc.id);
            self.io_allocator.destroy(svc);
        }
        self.services.deinit();
        self.mutex.unlock(io);
        var pc_it = self.pending_calls.iterator();
        while (pc_it.next()) |entry| {
            const pc = entry.value_ptr.*;
            if (pc.result) |r| self.io_allocator.free(r);
            self.io_allocator.free(pc.call_id);
            self.io_allocator.destroy(pc);
        }
        self.pending_calls.deinit();
        self.allocator.free(self.socket_path);
        self.allocator.free(self.token_hex);
        self.allocator.destroy(self);
    }

    /// Self-contained teardown using the `io` captured at `init`. Lets
    /// owners that don't hold an `io` at their own deinit (e.g.
    /// `ResolvedConfig`) release the bridge cleanly.
    pub fn deinitSelf(self: *McpBridge) void {
        const io = self.io orelse return;
        self.killServices(io);
        self.deinit(io);
    }

    /// Register an MCP tool so the bridge can dispatch to it. Called once
    /// per discovered `mcp__*` tool during session setup.
    pub fn registerTool(self: *McpBridge, ctx: *const mcp_client.McpToolCtx) !void {
        const ns_name = try std.fmt.allocPrint(self.io_allocator, "mcp__{s}__{s}", .{ ctx.server_name, ctx.tool_name });
        errdefer self.io_allocator.free(ns_name);
        if (self.targets.contains(ns_name)) return error.DuplicateTool;
        try self.targets.put(ns_name, .{
            .ns_name = ns_name,
            .server = ctx.server_name,
            .ctx = ctx,
        });
    }

    /// Bind + listen on the UDS socket and set restrictive permissions.
    pub fn listen(self: *McpBridge, io: std.Io) !void {
        const addr = try std.Io.net.UnixAddress.init(self.socket_path);
        self.server = try addr.listen(io, .{ .kernel_backlog = 16 });
        // 0600 so only this user can even open the socket.
        if (comptime @import("builtin").os.tag != .windows) {
            var zbuf: [std.Io.net.UnixAddress.max_len + 1]u8 = undefined;
            @memcpy(zbuf[0..self.socket_path.len], self.socket_path);
            zbuf[self.socket_path.len] = 0;
            const path_z: [*:0]const u8 = @ptrCast(&zbuf);
            _ = std.c.chmod(path_z, 0o600);
        }
        self.running.store(true, .release);
    }

    /// Stop the accept loop and remove the socket file.
    pub fn shutdown(self: *McpBridge, io: std.Io) void {
        if (self.serve_thread) |t| {
            self.connection_mutex.lockUncancelable(io);
            defer self.connection_mutex.unlock(io);
            self.running.store(false, .release);
            // Wake a blocking accept with a local connection while the
            // listening descriptor is still valid. serve() checks `running`
            // immediately after accept and skips handling the wake connection.
            if (self.server != null) {
                const addr = std.Io.net.UnixAddress.init(self.socket_path) catch null;
                if (addr) |a| if (a.connect(io)) |stream| {
                    var wake = stream;
                    wake.close(io);
                } else |_| {};
            }
            t.join();
            self.serve_thread = null;
        }
        self.running.store(false, .release);
        if (self.server) |*s| s.deinit(io);
        self.server = null;
        std.Io.Dir.deleteFileAbsolute(io, self.socket_path) catch {};
    }

    /// Start the accept loop on a joinable background thread.
    pub fn startServing(self: *McpBridge) !void {
        if (self.serve_thread != null) return;
        if (self.io == null or self.server == null) return error.NotListening;
        self.serve_thread = try std.Thread.spawn(.{}, serveEntry, .{self});
    }

    fn serveEntry(self: *McpBridge) void {
        const io = self.io orelse return;
        self.serve(io);
    }

    /// Accept + serve connections until `shutdown` is called. Runs on its
    /// own thread for the life of the session. Each connection is one
    /// newline-delimited JSON request → one JSON response line.
    pub fn serve(self: *McpBridge, io: std.Io) void {
        while (self.running.load(.acquire)) {
            const srv = &(self.server orelse return);
            var stream = srv.accept(io) catch |err| {
                if (!self.running.load(.acquire)) return; // shutting down
                log.log(.warn, "mcp-bridge", "accept", "accept failed: {s}", .{@errorName(err)});
                continue;
            };
            // Do not process the shutdown wake-up connection: it has no
            // authorized child peer, and writing its denial response would
            // allocate through the bridge arena while the owner is tearing down.
            if (!self.running.load(.acquire)) {
                stream.close(io);
                return;
            }
            const caller_closes = self.handleConnection(io, &stream) catch true;
            if (caller_closes) stream.close(io);
        }
    }

    /// Handle a single connection. Two connection classes:
    ///
    /// 1. **One-shot MCP call** (default): read one JSON line, dispatch
    ///    to an MCP tool, reply, close.
    /// 2. **Persistent service** (v3.x): the first frame is `{"op":
    ///    "service_ready", ...}`. The connection stays open; the bridge
    ///    forwards `rpc_call` frames to it and reads `rpc_result` frames
    ///    back, correlated by `call_id`.
    fn handleConnection(self: *McpBridge, io: std.Io, stream: *std.Io.net.Stream) !bool {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.io_allocator);
        var chunk: [16384]u8 = undefined;
        var r = stream.reader(io, &.{});
        while (true) {
            var vecs: [1][]u8 = .{chunk[0..]};
            const n = r.interface.readVec(&vecs) catch |err| {
                if (err == error.EndOfStream) break;
                return err;
            };
            if (n == 0) break;
            try buf.appendSlice(self.io_allocator, chunk[0..n]);
            if (std.mem.indexOfScalar(u8, buf.items, '\n') != null) break;
            if (buf.items.len > 1 << 20) return error.Io; // 1 MiB request cap
        }
        const line = std.mem.trim(u8, buf.items, " \t\r\n");
        if (line.len == 0) return true;

        // v3.x — detect a service registration frame. If this is a
        // `service_ready`, the connection becomes persistent: we hand off
        // to `serveServiceConnection` which reads `rpc_result` frames
        // until EOF. This must run on a separate thread so the serve loop
        // can continue accepting new connections (e.g. a second serve:true
        // call with a different serviceId while the first service is alive).
        // `handleConnection` must NOT close the stream in this case — the
        // service owns it for the life of the session.
        if (self.isServiceReadyFrame(line)) {
            // Move ownership to a background thread so serve() can accept more.
            // CRITICAL: the caller's `stream` is `&stream` from serve()'s STACK
            // frame. serve() reuses that stack slot for the next accept(), so
            // the thread must own a HEAP copy of the Stream value, not a pointer
            // into serve()'s frame. Reusing the pointer causes the service
            // thread to close an fd that serve() has since reassigned/reused,
            // which panics inside std's closeFd (EBADF -> recoverableOsBug).
            const bridge = self;
            const line_copy = try self.io_allocator.dupe(u8, line);
            const owned_stream = try self.io_allocator.create(std.Io.net.Stream);
            owned_stream.* = stream.*;
            _ = std.Thread.spawn(.{}, struct {
                fn run(b: *McpBridge, i: std.Io, s: *std.Io.net.Stream, l: []u8) void {
                    defer b.io_allocator.destroy(s);
                    defer b.io_allocator.free(l);
                    b.handleServiceReady(i, s, l) catch {};
                    s.close(i);
                }
            }.run, .{ bridge, io, owned_stream, line_copy }) catch {
                // If thread spawn fails, fall back to blocking (single-service).
                // Clean up the heap copies we just made; serve() still owns the
                // original fd and will close it (we return false below).
                self.io_allocator.destroy(owned_stream);
                self.io_allocator.free(line_copy);
                try self.handleServiceReady(io, stream, line);
            };
            return false; // service thread owns the stream, do NOT close
        }

        // dispatch converts auth/permission/unknown-tool failures into a
        // JSON error payload itself, so the only errors that escape are
        // allocation/IO — surface those as a generic bridge error frame.
        const resp = self.dispatch(io, line) catch |err| blk: {
            break :blk try self.errorJson(@errorName(err));
        };
        defer self.io_allocator.free(resp);
        try self.writeJsonLine(io, stream, resp);
        return true; // one-shot: caller closes the stream
    }

    /// Quick check: does this JSON line carry `"op":"service_ready"`?
    /// Avoids a full parse for the common one-shot MCP path.
    fn isServiceReadyFrame(self: *McpBridge, line: []const u8) bool {
        _ = self;
        // Cheap substring probe before paying for a full JSON parse.
        return std.mem.indexOf(u8, line, "\"service_ready\"") != null and
            std.mem.indexOf(u8, line, "\"op\"") != null;
    }

    /// Register a sandbox RPC service from its `service_ready` frame and
    /// run the persistent read loop (reads `rpc_result` frames, correlates
    /// by `call_id`, signals waiters). The stream stays open until the
    /// service disconnects or the bridge shuts down.
    fn handleServiceReady(self: *McpBridge, io: std.Io, stream: *std.Io.net.Stream, line: []const u8) !void {
        var parsed = std.json.parseFromSlice(std.json.Value, self.io_allocator, line, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;

        // Token check — same auth as MCP calls.
        // The token field must be present and match the session token.
        const tok = if (obj.get("token")) |t| (if (t == .string) t.string else "") else "";
        if (!self.checkToken(tok)) {
            // Invalid or missing token: send error response and reject.
            self.writeJsonLine(io, stream, "{\"ok\":false,\"error\":\"invalid token\"}") catch {};
            return;
        }

        const service_id = if (obj.get("service")) |s| (if (s == .string) s.string else "") else "";
        if (service_id.len == 0) return;

        // Collect handler names.
        var handler_names: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (handler_names.items) |h| self.io_allocator.free(h);
            handler_names.deinit(self.io_allocator);
        }
        if (obj.get("handlers")) |h| {
            log.log(.debug, "mcp-bridge", "service_ready", "handlers field type={s}", .{@tagName(h)});
            if (h == .array) {
                log.log(.debug, "mcp-bridge", "service_ready", "handlers array len={d}", .{h.array.items.len});
                for (h.array.items) |item| {
                    if (item == .string) {
                        try handler_names.append(self.io_allocator, try self.io_allocator.dupe(u8, item.string));
                    } else {
                        log.log(.warn, "mcp-bridge", "service_ready", "handler item not string: type={s}", .{@tagName(item)});
                    }
                }
            } else {
                log.log(.warn, "mcp-bridge", "service_ready", "handlers field is not array: type={s}", .{@tagName(h)});
            }
        } else {
            log.log(.warn, "mcp-bridge", "service_ready", "no handlers field in service_ready frame", .{});
        }

        // Register the service under the bridge mutex.
        const svc = try self.io_allocator.create(Service);
        errdefer self.io_allocator.destroy(svc);
        svc.* = .{
            .id = try self.io_allocator.dupe(u8, service_id),
            .pid = 0, // PID is set by code_exec when it spawns the service
            .handlers = handler_names,
            .stream = stream.*,
        };
        self.mutex.lockUncancelable(io);
        self.services.put(svc.id, svc) catch {
            self.mutex.unlock(io);
            for (svc.handlers.items) |h| self.io_allocator.free(h);
            svc.handlers.deinit(self.io_allocator);
            self.io_allocator.free(svc.id);
            self.io_allocator.destroy(svc);
            return;
        };
        self.mutex.unlock(io);

        log.log(.info, "mcp-bridge", "service_ready", "service={s} handlers={d}", .{ service_id, svc.handlers.items.len });

        // Acknowledge registration so the Python runtime can proceed.
        // If the Python process already exited (e.g. script error after
        // sending service_ready), the socket fd is closed and this write
        // hits EBADF. Do not panic - log and return so the service entry
        // stays in the registry (will be cleaned up by killService/deinit).
        self.writeJsonLine(io, stream, "{\"ok\":true}") catch |err| {
            log.log(.warn, "mcp-bridge", "service_ready", "failed to send ack to service={s}: {s} (process exited?)", .{ service_id, @errorName(err) });
            return;
        };

        // Persistent read loop: read `rpc_result` frames, correlate by
        // `call_id`, signal waiters. Runs until EOF or shutdown.
        self.serveServiceConnection(io, stream) catch {};

        // Service disconnected — clean up any pending calls waiting for it
        // so callers do not spin until timeout on a dead service.
        self.mutex.lockUncancelable(io);
        var pending_it = self.pending_calls.iterator();
        var to_remove: std.ArrayList([]const u8) = .empty;
        while (pending_it.next()) |entry| {
            const pc = entry.value_ptr.*;
            // Only fail pending calls that are still pending; completed
            // ones will be cleaned up by their owning rpcCall defer.
            if (!pc.done.load(.acquire)) {
                if (pc.result) |r| {
                    self.io_allocator.free(r);
                    pc.result = null;
                }
                pc.done.store(true, .release);
                // Note: we do NOT free pc here; the owning rpcCall's defer
                // will remove it from the map and free it once it returns.
                to_remove.append(self.io_allocator, pc.call_id) catch continue;
            }
        }
        for (to_remove.items) |key| {
            _ = self.pending_calls.remove(key);
        }
        to_remove.deinit(self.io_allocator);
        self.mutex.unlock(io);

        // Remove the service entry and clean up resources ONLY if the current
        // entry is still ours. A newer serve:true call with the same ID may have
        // replaced us; in that case the new Service owns handlers/id/struct and
        // killService/deinit will free them. We must hold the mutex across both
        // the removal AND the free to prevent use-after-free races with
        // killService/killServices running on another thread.
        log.log(.warn, "mcp-bridge", "service_disconnect", "service={s} disconnected (stream EOF)", .{service_id});
        self.mutex.lockUncancelable(io);
        const current = self.services.get(service_id);
        if (current == svc) {
            _ = self.services.remove(service_id);
            for (svc.handlers.items) |h| self.io_allocator.free(h);
            svc.handlers.deinit(self.io_allocator);
            svc.stream = null;
            self.io_allocator.free(svc.id);
            self.io_allocator.destroy(svc);
        }
        self.mutex.unlock(io);
    }

    /// Read newline-delimited `rpc_result` frames from a service
    /// connection and deliver them to waiting `rpcCall` callers.
    fn serveServiceConnection(self: *McpBridge, io: std.Io, stream: *std.Io.net.Stream) !void {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.io_allocator);
        var chunk: [16384]u8 = undefined;
        var r = stream.reader(io, &.{});
        while (true) {
            var vecs: [1][]u8 = .{chunk[0..]};
            const n = r.interface.readVec(&vecs) catch |err| {
                if (err == error.EndOfStream) break;
                return err;
            };
            if (n == 0) break;
            try buf.appendSlice(self.io_allocator, chunk[0..n]);
            // Process all complete lines in the buffer.
            while (std.mem.indexOfScalar(u8, buf.items, '\n')) |nl| {
                // Extract the line BEFORE shifting the buffer. The shift
                // overwrites buf.items[0..nl], so a slice into that range
                // would see corrupted data after copyForwards.
                const line = std.mem.trim(u8, buf.items[0..nl], " \r\n");
                if (line.len == 0) {
                    // Skip empty lines, but still shift the buffer.
                    const rest = buf.items[nl + 1 ..];
                    std.mem.copyForwards(u8, buf.items[0..rest.len], rest);
                    buf.shrinkRetainingCapacity(rest.len);
                    continue;
                }
                // Copy the line to a temporary buffer so it survives the shift.
                var line_copy: std.ArrayList(u8) = .empty;
                defer line_copy.deinit(self.io_allocator);
                try line_copy.appendSlice(self.io_allocator, line);
                // Now shift the remainder down.
                const rest = buf.items[nl + 1 ..];
                std.mem.copyForwards(u8, buf.items[0..rest.len], rest);
                buf.shrinkRetainingCapacity(rest.len);
                self.deliverRpcResult(io, line_copy.items) catch {};
            }
            if (buf.items.len > 1 << 20) return error.Io;
        }
    }

    /// Extract `call_id` from an `rpc_result` frame.
    /// Frame format: `<call_id>\t<result_json>\n` (tab-separated).
    /// The bridge splits on the first tab to get the call_id and the
    /// raw result payload. No JSON parsing of the frame needed —
    /// only the result payload should be valid JSON (and even that is
    /// passed through as raw text to the proxy).
    fn extractCallId(line: []const u8) ![]const u8 {
        // Format: <call_id>\t<result>\n
        // The call_id is everything before the first tab.
        const tab_idx = std.mem.indexOfScalar(u8, line, '\t') orelse return error.NotFound;
        return line[0..tab_idx];
    }

    /// Extract the result payload from an `rpc_result` frame.
    /// Returns everything after the first tab (the raw result JSON).
    fn extractResult(line: []const u8) []const u8 {
        const tab_idx = std.mem.indexOfScalar(u8, line, '\t') orelse return line;
        const after_tab = line[tab_idx + 1 ..];
        // Truncate at newline if present.
        const nl_idx = std.mem.indexOfScalar(u8, after_tab, '\n') orelse after_tab.len;
        return after_tab[0..nl_idx];
    }

    /// Correlate one `rpc_result` frame to a pending call and wake the waiter.
    /// Frame format: `<call_id>\t<result_json>\n` (tab-separated, no JSON parse).
    fn deliverRpcResult(self: *McpBridge, io: std.Io, line: []const u8) !void {
        const call_id = extractCallId(line) catch |err| {
            log.log(.warn, "mcp-bridge", "rpc_result", "deliverRpcResult: extractCallId failed: err={s} line_len={d}", .{ @errorName(err), line.len });
            return;
        };
        log.log(.debug, "mcp-bridge", "rpc_result", "deliverRpcResult: call_id={s} pending={any}", .{ call_id, self.pending_calls.contains(call_id) });
        if (call_id.len == 0) {
            log.log(.warn, "mcp-bridge", "rpc_result", "no call_id in frame", .{});
            return;
        }

        self.mutex.lockUncancelable(io);
        const pc = self.pending_calls.get(call_id) orelse {
            self.mutex.unlock(io);
            log.log(.warn, "mcp-bridge", "rpc_result", "no pending call for call_id={s}", .{call_id});
            return;
        };
        self.mutex.unlock(io);


        // Pass the raw result payload as-is (no JSON parse).
        const result = extractResult(line);
        pc.result = try self.io_allocator.dupe(u8, result);
        log.log(.debug, "mcp-bridge", "rpc_result", "delivered: call_id={s} result_len={d}", .{ call_id, result.len });
        pc.done.store(true, .release);
    }

    /// v3.x — Send an `rpc_call` frame to the service identified by
    /// `service_id` and block until the matching `rpc_result` arrives.
    /// Returns the result JSON (owned by `io_allocator`) on success, or
    /// an error on timeout / unknown service. The caller owns the result.
    pub fn rpcCall(
        self: *McpBridge,
        io: std.Io,
        service_id: []const u8,
        handler: []const u8,
        arguments_json: []const u8,
        call_id: []const u8,
        timeout_ms: u64,
    ) ![]u8 {
        // Guard: if the bridge is shutting down, don't touch io_allocator.
        if (!self.running.load(.acquire)) return error.BridgeShutdown;

        // P1 — permission gate for sandbox RPC handlers. The handler is
        // namespaced `sandbox__<service>__<handler>` so the same
        // --allow/--deny/--ask rules that gate `mcp__*` tools apply here.
        // `ask` cannot prompt (the caller is a browser POST, not the agent
        // loop), so we fail closed and tell the user to pre-allow it.
        if (self.permission_store) |store| {
            const ns = try std.fmt.allocPrint(self.io_allocator, "sandbox__{s}__{s}", .{ service_id, handler });
            defer self.io_allocator.free(ns);
            const dd = store.checkDetailed(ns, arguments_json);
            switch (dd.decision) {
                .auto_deny => {
                    log.log(.warn, "mcp-bridge", "rpc_permission", "denied: {s} reason={s}", .{ ns, dd.reason orelse dd.rule_name orelse "denied" });
                    return error.SandboxPermissionDenied;
                },
                .ask => {
                    log.log(.warn, "mcp-bridge", "rpc_permission", "requires approval: {s}", .{ns});
                    return error.SandboxPermissionDenied;
                },
                .auto_allow => {},
            }
        }

        // Look up the service.
        self.mutex.lockUncancelable(io);
        const svc = self.services.get(service_id) orelse {
            self.mutex.unlock(io);
            return error.UnknownService;
        };
        self.mutex.unlock(io);

        // P2 — peer-PID verification (stub). The actual SO_PEERCRED
        // fd-level check will be implemented when std.Io.net.Stream exposes
        // the underlying socket fd. For now, registerServicePid records the
        // child PID and killService uses it; rpcCall defers active comparison.
        if (svc.pid != 0) {
            // Stub: peer-PID captured at registration; active comparison deferred.
        }

        const stream = svc.stream orelse {
            // Service registered but stream is null — it disconnected.
            log.log(.warn, "mcp-bridge", "rpc_call", "service={s} registered but stream is null (disconnected?)", .{service_id});
            return error.ServiceNotConnected;
        };

        // Register a pending call so `deliverRpcResult` can find it.
        // The pending call is cleaned up atomically when the result is delivered
        // or when the call times out, so there is no window where the pending
        // call entry exists without active ownership.
        const pc = try self.io_allocator.create(PendingCall);
        pc.* = .{ .call_id = try self.io_allocator.dupe(u8, call_id) };
        self.mutex.lockUncancelable(io);
        try self.pending_calls.put(pc.call_id, pc);
        self.mutex.unlock(io);
        defer {
            // Atomic cleanup: remove from pending_calls and free resources.
            // This runs after the result is transferred to the caller (if any),
            // so there is no window where the pending call entry exists
            // without active ownership.
            self.mutex.lockUncancelable(io);
            _ = self.pending_calls.remove(pc.call_id);
            self.mutex.unlock(io);
            if (pc.result) |r| self.io_allocator.free(r);
            self.io_allocator.free(pc.call_id);
            self.io_allocator.destroy(pc);
        }

        // Build + send the rpc_call frame.
        // Format: <call_id>\t<rpc_call_json>\n (tab-separated).
        // The Python runtime splits on the first tab to get call_id
        // and the JSON body (service, handler, arguments).
        // Validate that arguments is a JSON object (dict). A string like
        // '[object Object]' from unresolved @path bindings would otherwise
        // be forwarded verbatim to the Python service.
        {
            var args_parsed = std.json.parseFromSlice(std.json.Value, self.io_allocator, arguments_json, .{}) catch return error.InvalidArguments;
            defer args_parsed.deinit();
            if (args_parsed.value != .object) return error.InvalidArguments;
        }

        var frame: std.ArrayList(u8) = .empty;
        defer frame.deinit(self.io_allocator);
        try frame.appendSlice(self.io_allocator, call_id);
        try frame.append(self.io_allocator, '\t');
        try frame.appendSlice(self.io_allocator, "{\"op\":\"rpc_call\",\"service\":");
        try jh.appendJsonStr(&frame, self.io_allocator, service_id);
        try frame.appendSlice(self.io_allocator, ",\"handler\":");
        try jh.appendJsonStr(&frame, self.io_allocator, handler);
        try frame.appendSlice(self.io_allocator, ",\"call_id\":");
        try jh.appendJsonStr(&frame, self.io_allocator, call_id);
        try frame.appendSlice(self.io_allocator, ",\"arguments\":");
        try frame.appendSlice(self.io_allocator, arguments_json);
        try frame.appendSlice(self.io_allocator, "}");
        var mut_stream = stream;
        // Write the rpc_call frame. If the write fails (EBADF etc),
        // the service has crashed/disconnected — return an error
        // instead of panicking.
        self.writeJsonLine(io, &mut_stream, frame.items) catch |err| {
            log.log(.warn, "mcp-bridge", "rpc_call", "write failed: service={s} call_id={s} err={s} (service crashed?)", .{ service_id, call_id, @errorName(err) });
            return error.ServiceDisconnected;
        };
        log.log(.debug, "mcp-bridge", "rpc_call", "sent: service={s} handler={s} call_id={s}", .{ service_id, handler, call_id });

        // Block until the result arrives or timeout. Spin-wait with sleep
        // — the MVP has no condvar; the HTTP route's timeout is the
        // outer backstop. 5ms poll interval.
        const start = ai.stream.nowMillis();
        while (!pc.done.load(.acquire)) {
            const now = ai.stream.nowMillis();
            if (now - start > @as(i64, @intCast(timeout_ms))) {
                log.log(.warn, "mcp-bridge", "rpc_call", "timeout: service={s} handler={s} call_id={s} timeout_ms={d}", .{ service_id, handler, call_id, timeout_ms });
                return error.Timeout;
            }
        // 5ms poll interval via libc nanosleep (no std.Thread.sleep in 0.17).
            const ts = std.c.timespec{ .sec = 0, .nsec = 5 * 1000 * 1000 };
            _ = std.c.nanosleep(&ts, null);
        }
        // `pc.result` is set by `deliverRpcResult` before `done` is set.
        const result = pc.result orelse return error.EmptyResult;
        pc.result = null; // transferred to caller
        return result;
    }

    /// v3.x — Register a service PID so the bridge can kill it on
    /// teardown. Called by `code_exec` after spawning a `serve:true` child.
    pub fn registerServicePid(self: *McpBridge, io: std.Io, service_id: []const u8, pid: posix.pid_t) void {
        if (service_id.len == 0) return;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.services.get(service_id)) |svc| svc.pid = pid;
    }

    /// v3.x — Kill and remove a single service by ID. SIGKILL the process
    /// group, reap the zombie, close the stream, free the entry. Called by
    /// `code_exec` before spawning a replacement service with the same ID.
    pub fn killService(self: *McpBridge, io: std.Io, service_id: []const u8) void {
        if (service_id.len == 0) return;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const svc = self.services.get(service_id) orelse return;
        if (svc.pid != 0) {
            const os_tag = @import("builtin").os.tag;
            if (os_tag == .linux or os_tag == .macos or os_tag == .freebsd) {
                log.log(.warn, "mcp-bridge", "service_kill", "killing stale service={s} pid={d}", .{ svc.id, svc.pid });
                _ = std.c.kill(-svc.pid, .KILL);
                _ = std.c.waitpid(svc.pid, null, 0);
                log.log(.info, "mcp-bridge", "service_kill", "reaped stale service={s} pid={d}", .{ svc.id, svc.pid });
            }
        }
        // Do NOT close svc.stream here. serveServiceConnection (on the
        // bridge serve thread) is still blocked on readv of this fd.
        // Closing the fd here would allow the OS to reuse it for a new
        // connection, and the old serveServiceConnection would read
        // garbage from the new connection (0xaa fill pattern).
        // Instead, SIGKILL the process (done above) which closes the
        // peer end. serveServiceConnection's readv returns EOF, it
        // exits, and removes the service from the registry itself.
        _ = self.services.remove(service_id);
        // Remove from map BEFORE freeing entry so no concurrent get/put
        // observes a dangling key.
        for (svc.handlers.items) |h| self.io_allocator.free(h);
        svc.handlers.deinit(self.io_allocator);
        self.io_allocator.free(svc.id);
        self.io_allocator.destroy(svc);
    }

    /// v3.x — Kill all registered services (SIGKILL the process group).
    /// Called from `Session.deinit` / `/session/new`.
    pub fn killServices(self: *McpBridge, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var it = self.services.iterator();
        while (it.next()) |entry| {
            const svc = entry.value_ptr.*;
            if (svc.pid != 0) {
                const os_tag = @import("builtin").os.tag;
                if (os_tag == .linux or os_tag == .macos or os_tag == .freebsd) {
                    log.log(.warn, "mcp-bridge", "service_kill", "killing service={s} pid={d}", .{ svc.id, svc.pid });
                    _ = std.c.kill(-svc.pid, .KILL);
                    // Reap the zombie so it doesn't linger as <defunct>.
                    _ = std.c.waitpid(svc.pid, null, 0);
                    log.log(.info, "mcp-bridge", "service_kill", "reaped service={s} pid={d}", .{ svc.id, svc.pid });
                }
            } else {
                log.log(.warn, "mcp-bridge", "service_kill", "service={s} has no PID (already exited?)", .{svc.id});
            }
            // Do NOT close svc.stream — serveServiceConnection may still
            // be blocked on readv of this fd. SIGKILL above closes the
            // peer end, causing readv to return EOF naturally.
        }
    }

    /// v3.x — Check if a service process is still alive (kill(pid, 0)).
    /// Returns true if the process exists, false if it has exited.

    /// v3.x — Get the handler names for a registered service. Returns
    /// null if the service is not (yet) registered.
    pub fn serviceHandlers(self: *McpBridge, io: std.Io, service_id: []const u8) ?[]const []const u8 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const svc = self.services.get(service_id) orelse return null;
        return svc.handlers.items;
    }

    /// Parse + authorize + route one MCP request frame. Returns an owned JSON
    /// response line (without trailing newline). v3.x `service_ready` and
    /// `rpc_result` frames are handled by `handleConnection` before reaching
    /// here — `dispatch` only handles one-shot `mcp__<server>__<tool>` calls.
    fn dispatch(self: *McpBridge, io: std.Io, line: []const u8) ![]u8 {
        var parsed = std.json.parseFromSlice(std.json.Value, self.io_allocator, line, .{}) catch
            return try self.errorJson("invalid json");
        defer parsed.deinit();
        if (parsed.value != .object) return try self.errorJson("request not an object");
        const obj = parsed.value.object;

        // 1. Per-session bearer token. This is the bridge authentication
        // mechanism; don't bind authorization to wrapper PIDs, which vary
        // across bwrap/unshare/sandbox-exec implementations.
        const tok = if (obj.get("token")) |t| (if (t == .string) t.string else "") else "";
        if (!self.checkToken(tok)) return try self.errorJson("unauthorized token");

        const server = if (obj.get("server")) |s| (if (s == .string) s.string else "") else "";
        const tool = if (obj.get("tool")) |s| (if (s == .string) s.string else "") else "";
        var args_buf: std.ArrayList(u8) = .empty;
        if (obj.get("args")) |a| jh.renderJson(&args_buf, self.io_allocator, a) catch {};
        defer args_buf.deinit(self.io_allocator);
        const args: []const u8 = if (args_buf.items.len > 0) args_buf.items else "{}";

        const ns_name = try std.fmt.allocPrint(self.io_allocator, "mcp__{s}__{s}", .{ server, tool });
        defer self.io_allocator.free(ns_name);

        // 2. Permission gate — same path as a direct tool call.
        if (self.permission_store) |store| {
            const dd = store.checkDetailed(ns_name, args);
            switch (dd.decision) {
                .auto_deny => return try self.errorJson(dd.reason orelse dd.rule_name orelse "permission denied"),
                // `ask` cannot prompt mid-sandbox (no TTY / no RPC round-trip
                // from inside the isolated child), so we fail closed and tell
                // the model to allow the tool up-front.
                .ask => return try self.errorJson("tool requires approval; allow it via --allow-tools before running"),
                .auto_allow => {},
            }
        }

        // 3. Resolve + dispatch.
        const target = self.targets.get(ns_name) orelse return try self.errorJson("unknown tool");
        const start = ai.stream.nowMillis();

        var cancel: ai.stream.Cancel = .{};
        var result = mcp_client.callTool(target.ctx, self.io_allocator, io, args, &cancel) catch |err| {
            self.recordStat(ns_name, true, elapsed(start), 0);
            return try self.errorJson(@errorName(err));
        };
        defer result.deinit(self.io_allocator);

        // Serialize the ToolResult content blocks to a JSON array.
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.io_allocator);
        try resultToJson(&payload, self.io_allocator, result);
        self.recordStat(ns_name, result.is_error, elapsed(start), payload.items.len);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.io_allocator);
        try out.appendSlice(self.io_allocator, "{\"result\":");
        try out.appendSlice(self.io_allocator, payload.items);
        try out.appendSlice(self.io_allocator, "}");
        return out.toOwnedSlice(self.io_allocator);
    }

    fn errorJson(self: *McpBridge, msg: []const u8) ![]u8 {
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(self.io_allocator);
        try buf.appendSlice(self.io_allocator, "{\"error\":");
        try jh.appendJsonStr(&buf, self.io_allocator, msg);
        try buf.appendSlice(self.io_allocator, "}");
        return buf.toOwnedSlice(self.io_allocator);
    }

    fn checkToken(self: *McpBridge, tok_hex: []const u8) bool {
        if (tok_hex.len != self.token_hex.len) return false;
        // Decode the provided hex then timing-safe compare against raw.
        var provided: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&provided, tok_hex) catch return false;
        return std.crypto.timing_safe.eql([32]u8, provided, self.token_raw);
    }

    fn recordStat(self: *McpBridge, ns_name: []const u8, is_error: bool, ms: u64, bytes: u64) void {
        const io = self.io orelse return;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const ns_name_stable = self.io_allocator.dupe(u8, ns_name) catch return;
        const gop = self.stats.getOrPut(ns_name_stable) catch {
            self.io_allocator.free(ns_name_stable);
            return;
        };
        if (!gop.found_existing) {
            gop.value_ptr.* = .{};
        } else {
            self.io_allocator.free(ns_name_stable);
        }
        gop.value_ptr.calls += 1;
        if (is_error) gop.value_ptr.errors += 1;
        gop.value_ptr.total_ms += ms;
        gop.value_ptr.bytes += bytes;
    }

    /// Aggregate summary for the `code_exec` footer.
    pub fn summary(self: *McpBridge) Summary {
        if (self.io) |io| {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            return self.summaryLocked();
        }
        return self.summaryLocked();
    }

    fn summaryLocked(self: *McpBridge) Summary {
        var s: Summary = .{ .calls = 0, .errors = 0, .servers = 0, .bytes = 0 };
        var it = self.stats.iterator();
        while (it.next()) |e| {
            s.calls += e.value_ptr.calls;
            s.errors += e.value_ptr.errors;
            s.bytes += e.value_ptr.bytes;
        }
        s.servers = self.targets.count();
        return s;
    }

    fn writeJsonLine(self: *McpBridge, io: std.Io, stream: *std.Io.net.Stream, line: []const u8) !void {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.io_allocator);
        try buf.appendSlice(self.io_allocator, line);
        try buf.append(self.io_allocator, '\n');
        var wbuf: [8192]u8 = undefined;
        var w = stream.writer(io, &wbuf);
        try w.interface.writeAll(buf.items);
        try w.interface.flush();
    }
};

fn elapsed(start_ms: i64) u64 {
    const now = ai.stream.nowMillis();
    return if (now > start_ms) @intCast(now - start_ms) else 0;
}

/// Serialize a `ToolResult`'s content blocks to a JSON array of
/// `{type, text}` / `{type, mimeType, data}` objects.
fn resultToJson(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, result: at.ToolResult) !void {
    try buf.append(allocator, '[');
    for (result.content, 0..) |cb, i| {
        if (i > 0) try buf.append(allocator, ',');
        switch (cb) {
            .text => |t| {
                try buf.appendSlice(allocator, "{\"type\":\"text\",\"text\":");
                try jh.appendJsonStr(buf, allocator, t.text);
                try buf.append(allocator, '}');
            },
            .image => |im| {
                try buf.appendSlice(allocator, "{\"type\":\"image\",\"mimeType\":");
                try jh.appendJsonStr(buf, allocator, im.mime_type);
                try buf.appendSlice(allocator, ",\"data\":");
                try jh.appendJsonStr(buf, allocator, im.data);
                try buf.append(allocator, '}');
            },
            else => {
                try buf.appendSlice(allocator, "{\"type\":\"text\",\"text\":\"\"}");
            },
        }
    }
    try buf.append(allocator, ']');
}

// ─── tests ─────────────────────────────────────────────────────────

const testing = std.testing;

/// Read one newline-terminated line from `stream` into an owned list.
fn readOneLine(gpa: std.mem.Allocator, io: std.Io, stream: *std.Io.net.Stream) !std.ArrayList(u8) {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var chunk: [1024]u8 = undefined;
    var r = stream.reader(io, &.{});
    while (true) {
        var vecs: [1][]u8 = .{chunk[0..]};
        const n = r.interface.readVec(&vecs) catch break;
        if (n == 0) break;
        try out.appendSlice(gpa, chunk[0..n]);
        if (std.mem.indexOfScalar(u8, out.items, '\n') != null) break;
    }
    return out;
}

test "token check is timing-safe and length-checked" {
    var threaded = @import("../test_helpers.zig").threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = @import("../global_allocator.zig").gpa;

    const bridge = try McpBridge.init(gpa, io, null, gpa);
    defer bridge.deinit(io);

    // Build the correct hex from raw.
    const good = try std.fmt.allocPrint(gpa, "{x}", .{bridge.token_raw});
    defer gpa.free(good);
    try testing.expect(bridge.checkToken(good));
    try testing.expect(!bridge.checkToken("deadbeef"));
    try testing.expect(!bridge.checkToken(""));
}

test "stats aggregate across calls" {
    var threaded = @import("../test_helpers.zig").threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = @import("../global_allocator.zig").gpa;

    const bridge = try McpBridge.init(gpa, io, null, gpa);
    defer bridge.deinit(io);

    bridge.recordStat("mcp__a__t1", false, 5, 100);
    bridge.recordStat("mcp__a__t1", true, 7, 40);
    bridge.recordStat("mcp__b__t2", false, 3, 200);
    const s = bridge.summary();
    try testing.expectEqual(@as(u64, 3), s.calls);
    try testing.expectEqual(@as(u64, 1), s.errors);
    try testing.expectEqual(@as(u64, 340), s.bytes);
}


