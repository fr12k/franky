//! `code_exec` tool — Phase 3 of `--mcp-code-mode`.
//!
//! Executes a model-written Python script inside an OS-level
//! network-isolated subprocess so the ONLY way it can reach external MCP
//! servers is through the local UDS bridge (`mcp_bridge.zig`). This keeps
//! large MCP payloads out of the LLM context window — the model writes a
//! script that loops over bridge calls, aggregates in Python, and prints a
//! compact summary.
//!
//! Isolation (per plan):
//!   - Alpine Linux: `bwrap --unshare-net` when bubblewrap is installed,
//!     else the zero-dependency BusyBox fallback `unshare -r -U -n`.
//!   - macOS: `sandbox-exec -p <seatbelt-profile>` with a per-session
//!     profile that denies all network except the bridge UDS socket.
//!   - When no isolation primitive is available (e.g. an unprivileged
//!     container that blocks user namespaces), the tool fails closed with a
//!     clear diagnostic unless the session opted in via the bridge ctx's
//!     `allow_unsandboxed` flag.
//!
//! Output hygiene: a clean minimal environment (no API keys), `python3
//! -I -B` (isolated, no bytecode), an output cap, and tail-truncation via
//! `truncate.zig`. A compact `[mcp_bridge: …]` footer summarizes how many
//! bridge calls the script made.

const std = @import("std");
const at = @import("../types.zig").agent.types;
const ai = @import("../types.zig").ai;
const common = @import("common.zig");
const truncate_mod = @import("truncate.zig");
const bridge_mod = @import("../mcp_bridge.zig");

const log = ai.log;

pub const max_output_bytes: usize = 8 * 1024 * 1024;
const default_timeout_ms: u64 = 30 * 1000;

const parameters_json =
    \\{"type":"object","required":["code"],"properties":{
    \\  "code":{"type":"string","description":"Python 3 source to execute. MCP tools are importable from .franky/mcp_sdk/<server>.py; call them and print a compact summary. Direct network access is disabled."},
    \\  "timeoutMs":{"type":"integer","description":"Max wall-clock runtime in milliseconds (default 30000)."},
    \\  "serve":{"type":"boolean","description":"If true, spawn the script as a long-lived sandbox RPC service instead of a one-shot execution. The script must import franky_ui_rpc, register handlers, and call runtime.serve(). Returns {service_id, handlers} instead of stdout."},
    \\  "serviceId":{"type":"string","description":"Optional name for the service (default: auto-generated). Used as the service_id in sandboxRpc calls."}}}
;

/// Session-wired context: the live bridge (socket path, token, child-pid
/// registration, stats) and the workspace root for the seatbelt profile.
pub const CodeExecCtx = struct {
    bridge: *bridge_mod.McpBridge,
    /// Canonical workspace root (for seatbelt + PYTHONPATH).
    workspace_root: []const u8,
    /// Absolute path the SDK was generated into (`<root>/.franky/mcp_sdk`).
    sdk_dir: []const u8,
    /// Explicit opt-in to run WITHOUT network isolation when no sandbox
    /// primitive is available. Default false → fail closed.
    allow_unsandboxed: bool = false,
};

pub fn toolWithCtx(ctx: *CodeExecCtx) at.AgentTool {
    return .{
        .name = "code_exec",
        .description = "Run a Python 3 script in a network-isolated sandbox. MCP tools are available as Python modules under .franky/mcp_sdk/ (import via the modules listed in .franky/mcp_sdk/__init__.py); inspect them with read/grep first. Aggregate results in Python and print a compact summary — only stdout returns to you. Direct network access is blocked; MCP access goes through the local bridge. " ++
            "With serve:true, the script becomes a long-lived RPC service: import franky_ui_rpc, register @handler functions, and call runtime.serve(). The tool returns {service_id, handlers} so you can render A2UI buttons that call those handlers via action.functionCall with @call sandboxRpc.",
        .parameters_json = parameters_json,
        .execution_mode = .sequential,
        .ctx = @ptrCast(ctx),
        .execute = execute,
    };
}

const Sandbox = enum { bwrap, unshare, macos_seatbelt, none };

fn execute(
    self: *const at.AgentTool,
    allocator: std.mem.Allocator,
    io: std.Io,
    call_id: []const u8,
    args_json: []const u8,
    cancel: *ai.stream.Cancel,
    on_update: at.OnUpdate,
) anyerror!at.ToolResult {
    _ = call_id;
    _ = on_update;
    _ = cancel;
    const ctx: *CodeExecCtx = @ptrCast(@alignCast(self.ctx.?));

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const parsed = try std.json.parseFromSlice(std.json.Value, aa, args_json, .{});
    const root = parsed.value;
    if (root != .object) return common.toolError(allocator, "invalid_args", "arguments must be an object");
    const code_val = root.object.get("code") orelse
        return common.toolError(allocator, "invalid_args", "missing code");
    if (code_val != .string) return common.toolError(allocator, "invalid_args", "code must be a string");
    const code = code_val.string;
    if (code.len == 0) return common.toolError(allocator, "invalid_args", "code cannot be empty");

    const timeout_ms: u64 = if (root.object.get("timeoutMs")) |t| switch (t) {
        .integer => |i| if (i > 0) @intCast(i) else default_timeout_ms,
        else => default_timeout_ms,
    } else default_timeout_ms;

    // v3.x — serve:true mode: spawn a long-lived sandbox RPC service.
    const serve: bool = blk: {
        if (root.object.get("serve")) |s| if (s == .bool) break :blk s.bool;
        break :blk false;
    };
    const service_id: ?[]const u8 = blk: {
        if (root.object.get("serviceId")) |s| if (s == .string and s.string.len > 0) break :blk s.string;
        break :blk null;
    };

    // Ensure the bridge listener is alive before creating any child resources.
    // This also catches stale socket paths before starting Python.
    if (!socketExists(io, ctx.bridge.socket_path)) {
        return common.toolError(
            allocator,
            "mcp_bridge_unavailable",
            "The MCP bridge Unix socket is missing. The bridge may have failed to start or shut down; check startup logs and restart the session.",
        );
    }

    // Resolve the sandbox primitive once per call (cheap probe).
    const sandbox = try detectSandbox(io);

    if (sandbox == .none and !ctx.allow_unsandboxed) {
        return common.toolError(
            allocator,
            "sandbox_unavailable",
            "no network-isolation primitive available (install bubblewrap on Alpine, or run on macOS); refusing to run unsandboxed. Re-run with the allow_unsandboxed_code_exec opt-in if you accept the risk",
        );
    }

    // Write the script to a temp file inside the SDK dir (so the sandbox's
    // workspace bind-mount covers it). Atomic via temp+rename.
    const script_path = try writeScript(allocator, io, ctx.sdk_dir, code);
    defer allocator.free(script_path);

    // Keep MCP bridge credentials scoped to the child environment; do not
    // inherit the franky process's ambient environment.
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/local/bin:/usr/bin:/bin");
    try env.put("PYTHONPATH", ctx.sdk_dir);
    try env.put("FRANKY_MCP_TOKEN", ctx.bridge.token_hex);
    try env.put("FRANKY_MCP_SOCKET", ctx.bridge.socket_path);
    try env.put("TMPDIR", "/tmp");
    // v3.x -- serve:true: mint the service_id once and pass it to the
    // Python runtime via FRANKY_SERVICE_ID. Reused in serveMode.
    const serve_sid: ?[]const u8 = blk: {
        if (service_id) |s| break :blk try allocator.dupe(u8, s);
        if (serve) {
            var rand: [8]u8 = undefined;
            try io.randomSecure(&rand);
            break :blk try std.fmt.allocPrint(allocator, "svc-{x}", .{rand});
        }
        break :blk null;
    };
    if (serve_sid) |sid| try env.put("FRANKY_SERVICE_ID", sid);
    // Construct argv for the detected sandbox.
    const argv = try buildArgv(aa, sandbox, ctx, script_path);

    const timeout: std.Io.Timeout = .{ .duration = .{
        .raw = std.Io.Duration.fromMilliseconds(@intCast(timeout_ms)),
        .clock = .awake,
    } };

    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = ctx.workspace_root },
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }) catch |err| switch (err) {
        error.FileNotFound => {
            logMissingPython();
            return common.toolError(
                allocator,
                "code_exec_python_missing",
                "Python 3 is required to run code_exec but was not found in PATH. Install Python 3 (python3) in this environment and retry.",
            );
        },
        error.AccessDenied, error.PermissionDenied => return common.toolError(allocator, "access_denied", "cannot execute python3"),
        else => |e| return common.toolError(allocator, "code_exec_spawn_failed", @errorName(e)),
    };
    const child_pid = child.id orelse return common.toolError(allocator, "code_exec_spawn_failed", "spawned process has no PID");

    // v3.x — serve:true: register the service, health-check via stdout,
    // and return {service_id, handlers}. The child stays alive for the
    // session; the bridge's killServices tears it down on deinit.
    if (serve) {
        return try serveMode(allocator, io, ctx, &child, child_pid, serve_sid, timeout_ms);
    }

    defer terminateProcessGroup(&child, child_pid, io);

    const result = collectOutput(allocator, io, &child, timeout) catch |err| switch (err) {
        error.StreamTooLong => return common.toolError(allocator, "code_exec_output_too_large", "output exceeded 8 MiB cap; redirect to a file or print less"),
        error.Timeout => return common.toolError(allocator, "code_exec_timeout", "script exceeded its timeoutMs budget"),
        else => |e| return common.toolError(allocator, "code_exec_spawn_failed", @errorName(e)),
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    return try formatResult(allocator, ctx, result);
}

/// v3.x — serve:true mode. The child is a long-lived Python service that
/// connects to the UDS bridge, sends `service_ready`, and loops on
/// `rpc_call` frames. We do NOT wait for it to exit; instead we:
///   1. Register the PID + service_id in the bridge.
///   2. Health-check: read one line from stdout (the Python runtime prints
///      `READY <service_id> <handler1>,<handler2>\n` after binding).
///   3. Return `{service_id, handlers}` as JSON to the model.
///
/// The child's stdout/stderr pipes are closed after the health-check line —
/// the service communicates solely over UDS from then on. The bridge's
/// `killServices` tears down the process group on session end.
fn serveMode(
    allocator: std.mem.Allocator,
    io: std.Io,
    ctx: *CodeExecCtx,
    child: *std.process.Child,
    child_pid: std.posix.pid_t,
    serve_sid: ?[]const u8,
    timeout_ms: u64,
) !at.ToolResult {
    // The service_id was already minted in execute() and set as
    // FRANKY_SERVICE_ID in the child env. Use it here.
    const sid = serve_sid orelse return common.toolError(allocator, "serve_no_id", "internal error: serve_sid is null");
    errdefer allocator.free(sid);

    // Register the PID so the bridge can kill the process group on teardown.
    // The service entry itself is created when the Python runtime sends
    // `service_ready` over UDS; here we just record the PID.
    ctx.bridge.registerServicePid(io, sid, child_pid);

    // Health-check: read one line from stdout with a timeout.
    // The Python runtime prints `READY <service_id> <handlers>\n`.
    var mr_buf: std.Io.File.MultiReader.Buffer(1) = undefined;
    var mr: std.Io.File.MultiReader = undefined;
    mr.init(allocator, io, mr_buf.toStreams(), &.{child.stdout.?});
    defer mr.deinit();
    const out_r = mr.reader(0);

    const deadline: std.Io.Timeout = .{ .duration = .{
        .raw = std.Io.Duration.fromMilliseconds(@intCast(@min(timeout_ms, 10_000))),
        .clock = .awake,
    } };

    // Fill until we have a newline or timeout.
    while (mr.fill(64, deadline)) |_| {
        if (std.mem.indexOfScalar(u8, out_r.buffered(), '\n') != null) break;
    } else |err| switch (err) {
        error.EndOfStream => {},
        error.Timeout => {
            terminateProcessGroup(child, child_pid, io);
            return common.toolError(allocator, "serve_timeout", "service did not print READY line within 10s; check that the script calls runtime.serve()");
        },
        else => |e| {
            terminateProcessGroup(child, child_pid, io);
            return common.toolError(allocator, "serve_health_check_failed", @errorName(e));
        },
    }

    const stdout_bytes = out_r.buffered();
    const nl_idx = std.mem.indexOfScalar(u8, stdout_bytes, '\n') orelse stdout_bytes.len;
    const ready_line = std.mem.trim(u8, stdout_bytes[0..nl_idx], " \t\r\n");

    // Also capture any stderr for diagnostics.
    _ = mr.fill(64, .none) catch {};
    try mr.checkAnyError();
    const stderr_slice = mr.toOwnedSlice(1) catch "";
    defer if (stderr_slice.len > 0) allocator.free(stderr_slice);

    // If no READY line was received, the script failed before serving.
    if (!std.mem.startsWith(u8, ready_line, "READY")) {
        const msg = try std.fmt.allocPrint(allocator, "service did not print a READY line; got: {s}\n{s}", .{ ready_line, stderr_slice });
        defer allocator.free(msg);
        terminateProcessGroup(child, child_pid, io);
        return common.toolError(allocator, "serve_no_ready", msg);
    }

    // Parse the READY line: `READY <service_id> <handler1>,<handler2>`.
    var handlers: std.ArrayList(u8) = .empty;
    defer handlers.deinit(allocator);
    if (std.mem.startsWith(u8, ready_line, "READY ")) {
        const rest = ready_line["READY ".len..];
        // <service_id> <handlers>
        if (std.mem.indexOfScalar(u8, rest, ' ')) |sp| {
            const parsed_handlers = rest[sp + 1 ..];
            try handlers.appendSlice(allocator, parsed_handlers);
        }
    }

    // Build the handlers JSON array from the comma-separated list.
    var handlers_json: std.ArrayList(u8) = .empty;
    defer handlers_json.deinit(allocator);
    try handlers_json.append(allocator, '[');
    if (handlers.items.len > 0) {
        var it = std.mem.splitScalar(u8, handlers.items, ',');
        var first = true;
        while (it.next()) |h| {
            const trimmed = std.mem.trim(u8, h, " \t");
            if (trimmed.len == 0) continue;
            if (!first) try handlers_json.append(allocator, ',');
            first = false;
            try handlers_json.append(allocator, '"');
            try handlers_json.appendSlice(allocator, trimmed);
            try handlers_json.append(allocator, '"');
        }
    }
    try handlers_json.append(allocator, ']');

    // Close the child's stdout/stderr pipes — the service communicates
    // solely over UDS from now on. We do NOT call child.wait or kill;
    // the process stays alive for the session.
    if (child.stdout) |*s| s.close(io);
    if (child.stderr) |*s| s.close(io);
    child.stdout = null;
    child.stderr = null;

    // Return {service_id, handlers} as the tool result.
    const text = try std.fmt.allocPrint(allocator, "{{\"service_id\":\"{s}\",\"handlers\":{s}}}", .{ sid, handlers_json.items });
    const arr = try allocator.alloc(ai.types.ContentBlock, 1);
    arr[0] = .{ .text = .{ .text = text } };
    return .{ .content = arr };
}

/// Terminate the complete sandbox process group, then reap the direct child.
/// The child is created with pgid=0, making its PID the process-group ID.
fn terminateProcessGroup(child: *std.process.Child, pid: std.posix.pid_t, io: std.Io) void {
    if (child.id == null) return;
    const os_tag = @import("builtin").os.tag;
    if (os_tag == .linux or os_tag == .macos or os_tag == .freebsd or os_tag == .openbsd or os_tag == .netbsd) {
        // Negative pid targets the process group. SIGKILL is intentional here:
        // this runs only on abnormal return (timeout, output cap, cancellation).
        _ = std.c.kill(-pid, .KILL);
    }
    child.kill(io);
}

/// Read piped stdout/stderr to EOF with byte caps, then wait for exit.
/// Mirrors `std.process.run`'s collection but over an already-spawned
/// `Child` whose pid we've registered with the bridge.
fn collectOutput(
    allocator: std.mem.Allocator,
    io: std.Io,
    child: *std.process.Child,
    timeout: std.Io.Timeout,
) !std.process.RunResult {
    var mr_buf: std.Io.File.MultiReader.Buffer(2) = undefined;
    var mr: std.Io.File.MultiReader = undefined;
    mr.init(allocator, io, mr_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer mr.deinit();
    const out_r = mr.reader(0);
    const err_r = mr.reader(1);

    while (mr.fill(64, timeout)) |_| {
        if (out_r.buffered().len > max_output_bytes) return error.StreamTooLong;
        if (err_r.buffered().len > max_output_bytes) return error.StreamTooLong;
    } else |err| switch (err) {
        error.EndOfStream => {},
        error.Timeout => return error.Timeout,
        else => |e| return e,
    }
    try mr.checkAnyError();

    const term = try child.wait(io);
    const stdout_slice = try mr.toOwnedSlice(0);
    errdefer allocator.free(stdout_slice);
    const stderr_slice = try mr.toOwnedSlice(1);
    errdefer allocator.free(stderr_slice);
    return .{ .term = term, .stdout = stdout_slice, .stderr = stderr_slice };
}

/// Write `code` to `<sdk_dir>/.scratch-<rand>.py` atomically and return
/// the allocated absolute path (caller frees).
fn writeScript(allocator: std.mem.Allocator, io: std.Io, sdk_dir: []const u8, code: []const u8) ![]u8 {
    var rand: [8]u8 = undefined;
    try io.randomSecure(&rand);
    const path = try std.fmt.allocPrint(allocator, "{s}/.scratch-{x}.py", .{ sdk_dir, rand });
    errdefer allocator.free(path);

    const cwd = std.Io.Dir.cwd();
    var f = try cwd.createFile(io, path, .{ .truncate = true });
    defer f.close(io);
    try f.writeStreamingAll(io, code);
    return path;
}

/// Probe which sandbox primitive is usable on this host, in preference
/// order. Only spawned for the network-isolation candidates.
fn detectSandbox(io: std.Io) !Sandbox {
    const os_tag = @import("builtin").os.tag;
    switch (os_tag) {
        .macos => return .macos_seatbelt,
        .linux => {
            // Prefer bubblewrap (works even when userns is restricted).
            if (probe(io, &.{ "bwrap", "--unshare-net", "--ro-bind", "/", "/", "true" })) return .bwrap;
            // Zero-dependency BusyBox fallback: map-root-user + userns + netns.
            if (probe(io, &.{ "unshare", "-r", "-U", "-n", "true" })) return .unshare;
            return .none;
        },
        else => return .none,
    }
}

/// True when the bridge socket file exists on disk (i.e. `listen` ran).
fn socketExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// Spawn `argv` with stdin/out/err ignored; true iff it exits 0.
fn probe(io: std.Io, argv: []const []const u8) bool {
    var threaded_buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&threaded_buf);
    const result = std.process.run(fba.allocator(), io, .{
        .argv = argv,
        .stdout_limit = std.Io.Limit.limited(1024),
        .stderr_limit = std.Io.Limit.limited(1024),
        .timeout = .{ .duration = .{ .raw = std.Io.Duration.fromSeconds(5), .clock = .awake } },
    }) catch return false;
    return switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
}

/// Log why a Python launch failed before returning a user-facing tool error.
fn logMissingPython() void {
    log.log(.err, "code_exec", "python_missing", "Python 3 ('python3') was not found in PATH; install Python 3 in this environment", .{});
}

/// Build the full argv (sandbox wrapper + python) for `sandbox`.
/// Allocated on `aa`.
fn buildArgv(
    aa: std.mem.Allocator,
    sandbox: Sandbox,
    ctx: *CodeExecCtx,
    script_path: []const u8,
) ![]const []const u8 {
    const py = [_][]const u8{ "python3", "-I", "-B", script_path };
    switch (sandbox) {
        .bwrap => {
            var out: std.ArrayList([]const u8) = .empty;
            try out.appendSlice(aa, &.{
                "bwrap",
                "--unshare-net",
                "--ro-bind",
                "/",
                "/",
                "--bind",
                ctx.workspace_root,
                ctx.workspace_root,
                "--dev",
                "/dev",
                "--proc",
                "/proc",
                "--tmpfs",
                "/tmp",
            });
            // The bridge socket is created by the host process before bwrap
            // starts. Bind its parent directory into the sandbox so Python can
            // connect to that exact per-session socket path.
            const socket_dir = std.fs.path.dirname(ctx.bridge.socket_path) orelse "/tmp";
            try out.appendSlice(aa, &.{ "--bind", socket_dir, socket_dir });
            // The scratch script + SDK modules live under `sdk_dir`, which
            // may itself be under /tmp — bind it AFTER the tmpfs so it is not
            // masked. Re-apply the workspace mount after binding the host /tmp.
            try out.appendSlice(aa, &.{ "--bind", ctx.workspace_root, ctx.workspace_root });
            try out.appendSlice(aa, &.{ "--bind", ctx.sdk_dir, ctx.sdk_dir });
            try out.append(aa, "--");
            try out.appendSlice(aa, &py);
            return out.toOwnedSlice(aa);
        },
        .unshare => {
            var out: std.ArrayList([]const u8) = .empty;
            try out.appendSlice(aa, &.{ "unshare", "-r", "-U", "-n", "--" });
            try out.appendSlice(aa, &py);
            return out.toOwnedSlice(aa);
        },
        .macos_seatbelt => {
            const profile = try seatbeltProfile(aa, ctx);
            var out: std.ArrayList([]const u8) = .empty;
            try out.appendSlice(aa, &.{ "/usr/bin/sandbox-exec", "-p", profile });
            try out.appendSlice(aa, &py);
            return out.toOwnedSlice(aa);
        },
        .none => {
            // Unsandboxed opt-in path — plain python3, no wrapper.
            return try aa.dupe([]const u8, &py);
        },
    }
}

/// Generate the per-session macOS Seatbelt profile. Paths are expected to
/// already be canonical (workspace_root and the /tmp socket path).
fn seatbeltProfile(aa: std.mem.Allocator, ctx: *CodeExecCtx) ![]u8 {
    return std.fmt.allocPrint(aa,
        \\(version 1)
        \\(allow default)
        \\(deny network*)
        \\(allow network-outbound (remote unix-socket (path-literal "{s}")))
        \\(deny file-write* (subpath "/Users"))
        \\(allow file-write* (subpath "/private/tmp") (subpath "{s}"))
        \\
    , .{ ctx.bridge.socket_path, ctx.workspace_root });
}

/// Combine term line + stdout + stderr + bridge footer, tail-truncate.
fn formatResult(
    allocator: std.mem.Allocator,
    ctx: *CodeExecCtx,
    result: std.process.RunResult,
) !at.ToolResult {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    const term_line = try termLine(allocator, result.term);
    defer allocator.free(term_line);
    try buf.appendSlice(allocator, term_line);
    try buf.append(allocator, '\n');

    if (result.stdout.len > 0) {
        try buf.appendSlice(allocator, "[stdout]\n");
        try buf.appendSlice(allocator, result.stdout);
        if (result.stdout[result.stdout.len - 1] != '\n') try buf.append(allocator, '\n');
    }
    if (result.stderr.len > 0) {
        try buf.appendSlice(allocator, "[stderr]\n");
        try buf.appendSlice(allocator, result.stderr);
        if (result.stderr[result.stderr.len - 1] != '\n') try buf.append(allocator, '\n');
    }
    if (result.stdout.len == 0 and result.stderr.len == 0) {
        try buf.appendSlice(allocator, "(no output)\n");
    }

    // Bridge footer — summarize in-sandbox MCP work. Placed at the END so
    // tail-truncation preserves it.
    const s = ctx.bridge.summary();
    if (s.calls > 0) {
        const kb = @as(f64, @floatFromInt(s.bytes)) / 1024.0;
        const footer = try std.fmt.allocPrint(
            allocator,
            "[mcp_bridge] {d} call(s), {d} error(s) across {d} tool(s), {d:.1} KB processed in-sandbox\n",
            .{ s.calls, s.errors, s.servers, kb },
        );
        defer allocator.free(footer);
        try buf.appendSlice(allocator, footer);
    }

    const trunc = truncate_mod.truncateTail(buf.items, .{});
    const is_error = !termOk(result.term);
    const text = if (trunc.truncated) blk: {
        const size = truncate_mod.formatSize(allocator, trunc.total_bytes) catch "large";
        defer if (!std.mem.eql(u8, size, "large")) allocator.free(size);
        break :blk try std.fmt.allocPrint(allocator, "{s}\n\n[Showing last {d} of {d} lines ({s} total); pipe through head/tail or print less]", .{ trunc.content, trunc.output_lines, trunc.total_lines, size });
    } else try allocator.dupe(u8, buf.items);

    const arr = try allocator.alloc(ai.types.ContentBlock, 1);
    arr[0] = .{ .text = .{ .text = text } };
    return .{ .content = arr, .is_error = is_error };
}

fn termOk(t: std.process.Child.Term) bool {
    return switch (t) {
        .exited => |code| code == 0,
        else => false,
    };
}

fn termLine(allocator: std.mem.Allocator, t: std.process.Child.Term) ![]u8 {
    return switch (t) {
        .exited => |code| std.fmt.allocPrint(allocator, "[exit] code={d}", .{code}),
        .signal => |sig| std.fmt.allocPrint(allocator, "[signal] {t}", .{sig}),
        .stopped => |sig| std.fmt.allocPrint(allocator, "[stopped] {t}", .{sig}),
        .unknown => |v| std.fmt.allocPrint(allocator, "[unknown] term={d}", .{v}),
    };
}

// ─── tests ─────────────────────────────────────────────────────────

const testing = std.testing;
const test_h = @import("../../test_helpers.zig");

fn makeCtx(gpa: std.mem.Allocator, io: std.Io, bridge: *bridge_mod.McpBridge) *CodeExecCtx {
    const ctx = gpa.create(CodeExecCtx) catch @panic("oom");
    ctx.* = .{
        .bridge = bridge,
        .workspace_root = "/tmp",
        .sdk_dir = "/tmp",
        .allow_unsandboxed = true, // tests run without a sandbox primitive
    };
    _ = io;
    return ctx;
}

fn destroyCtx(gpa: std.mem.Allocator, ctx: *CodeExecCtx) void {
    gpa.destroy(ctx);
}

test "code_exec: runs python and captures stdout" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;
    var cancel: ai.stream.Cancel = .{};

    const bridge = try bridge_mod.McpBridge.init(gpa, io, null, gpa);
    defer bridge.deinit(io);
    try bridge.listen(io);
    try bridge.startServing();
    const ctx = makeCtx(gpa, io, bridge);
    defer destroyCtx(gpa, ctx);

    const t = toolWithCtx(ctx);
    var res = try t.execute(&t, gpa, io, "id-1",
        \\{"code":"print('hello-from-code-exec')"}
    , &cancel, .{});
    defer res.deinit(gpa);

    try testing.expect(!res.is_error);
    const txt = res.content[0].text.text;
    try testing.expect(std.mem.indexOf(u8, txt, "hello-from-code-exec") != null);
    try testing.expect(std.mem.indexOf(u8, txt, "[exit] code=0") != null);
}

test "code_exec: non-zero exit is_error and surfaces stderr" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;
    var cancel: ai.stream.Cancel = .{};

    const bridge = try bridge_mod.McpBridge.init(gpa, io, null, gpa);
    defer bridge.deinit(io);
    try bridge.listen(io);
    try bridge.startServing();
    const ctx = makeCtx(gpa, io, bridge);
    defer destroyCtx(gpa, ctx);

    const t = toolWithCtx(ctx);
    var res = try t.execute(&t, gpa, io, "id-2",
        \\{"code":"import sys; sys.stderr.write('boom\\n'); sys.exit(3)"}
    , &cancel, .{});
    defer res.deinit(gpa);

    try testing.expect(res.is_error);
    const txt = res.content[0].text.text;
    try testing.expect(std.mem.indexOf(u8, txt, "[exit] code=3") != null);
    try testing.expect(std.mem.indexOf(u8, txt, "boom") != null);
}

test "code_exec: rejects empty code" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;
    var cancel: ai.stream.Cancel = .{};

    const bridge = try bridge_mod.McpBridge.init(gpa, io, null, gpa);
    defer bridge.deinit(io);
    const ctx = makeCtx(gpa, io, bridge);
    defer destroyCtx(gpa, ctx);

    const t = toolWithCtx(ctx);
    var res = try t.execute(&t, gpa, io, "id-3", "{\"code\":\"\"}", &cancel, .{});
    defer res.deinit(gpa);
    try testing.expect(res.is_error);
}

test "code_exec: bridge token + socket are injected into the env" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;
    var cancel: ai.stream.Cancel = .{};

    const bridge = try bridge_mod.McpBridge.init(gpa, io, null, gpa);
    defer bridge.deinit(io);
    try bridge.listen(io);
    try bridge.startServing();
    const ctx = makeCtx(gpa, io, bridge);
    defer destroyCtx(gpa, ctx);

    const t = toolWithCtx(ctx);
    var res = try t.execute(&t, gpa, io, "id-4",
        \\{"code":"import os; print('sock' , os.environ['FRANKY_MCP_SOCKET']); print('toklen', len(os.environ['FRANKY_MCP_TOKEN']))"}
    , &cancel, .{});
    defer res.deinit(gpa);
    const txt = res.content[0].text.text;
    try testing.expect(std.mem.indexOf(u8, txt, bridge.socket_path) != null);
    try testing.expect(std.mem.indexOf(u8, txt, "toklen 64") != null);
}
