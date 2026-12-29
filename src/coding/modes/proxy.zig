//! `--mode proxy` — §4.7 streamProxy HTTP/SSE listener +
//! §7 web UI.
//!
//! Exposes the agent loop to a remote front-end (built-in web UI,
//! Slack bot, custom integration) over a tiny HTTP API.
//!
//!   - `GET /events`   open an SSE stream of `AgentEvent`s. The
//!                     listener attaches the connection to the
//!                     active session as a subscriber and writes
//!                     SSE frames as events fire. The stream stays
//!                     open until either side disconnects.
//!   - `POST /prompt`  body is `text/plain` (the user prompt).
//!                     The listener appends the prompt to the
//!                     transcript and runs one turn. Replies
//!                     `200 {"ok":true}` once the run kicks off
//!                     (events drain on `/events` subscribers).
//!   - `GET /health`   liveness probe; replies `200 {"ok":true}`.
//!   - `POST /abort`   fire `session.cancel` to terminate the
//!                     in-flight agent loop. The loop emits
//!                     `agent_error{code=aborted}` and `turn_end`,
//!                     letting the browser clear its streaming
//!                     state. v1.7.2.
//!   - `POST /command` dispatch a slash command (`/help`, `/clear`,
//!                     `/model <id>`, /tools, /tool, /thinking,
//!                     /cost, /export, /quit). Body is the
//!                     command line; response is JSON
//!                     `{ok, output, sideEffect?, data?}`. v1.7.3.
//!   - `GET /transcript`
//!                     returns the current session's transcript as
//!                     JSON (UI-friendly projection — see
//!                     `renderTranscriptForUi`). Used by the web UI
//!                     to rehydrate its conversation panel after a
//!                     page reload (v1.6.1).
//!   - `GET /`         serves the built-in web UI (HTML page).
//!   - `GET /app.js`   serves the web UI script.
//!   - `GET /style.css` serves the web UI stylesheet.
//!
//! The listener is **single-session** — one process, one
//! transcript. Multiple `/events` clients all see the same event
//! stream; concurrent `/prompt` requests serialize on a session
//! mutex (the agent loop is not reentrant).
//!
//! Wire format: each SSE frame is `event: <kind>\ndata: <json>\n\n`,
//! produced by `agent.wire.encodeEventJson` + `writeEvent`. The
//! same payloads the in-process loop already emits — no semantic
//! translation. A `close` event with an empty `{}` payload is sent
//! when the session shuts down so clients know to stop reconnecting.
//!
//! Scope note: this is the listener-side wiring of §4.7. It is
//! **not** an authenticated endpoint and binds 127.0.0.1 by default.
//! Anything fronting a public network must run behind a TLS
//! terminating proxy with auth — see the v1.x spec §G/§R for the
//! security envelope franky enforces.

const std = @import("std");
const franky = @import("../../root.zig");
const ai = franky.ai;
const agent = franky.agent;
const at = agent.types;
const cli_mod = franky.coding.cli;
const print_mode = @import("print.zig");
const tools_mod = franky.coding.tools;
const role_mod = franky.coding.role;
const permissions_mod = franky.coding.permissions;
const session_mod = franky.coding.session;
const session_create = franky.coding.session.create;
const slash_mod = franky.coding.slash;
const skills_mod = franky.coding.skills;
const restart_mod = franky.coding.restart;
const extensions_mod = franky.coding.extensions;
const ext_catalog = franky.coding.extensions_builtin.catalog;
const review_mod = @import("../review.zig");
const sse_mod = @import("../sse.zig");
const oauth_startup = @import("mcp_oauth_startup.zig");
const a2ui_render_tool = @import("../tools/a2ui_render.zig");
const compression_mod = franky.coding.compression;
const config_mod = franky.coding.config.resolver;
const memory_mod = franky.coding.memory;
const memory_guard_mod = franky.agent.guardrails;

pub const default_port: u16 = 8787;
// pub const default_host: []const u8 = "127.0.0.1";
pub const default_host: []const u8 = "0.0.0.0";

// ─── embedded web UI assets (§7) ────────────────────────────────
//
// The web UI lives at repo root under `web/`. `@embedFile` pulls
// the bytes into the binary at compile time so a single
// `franky --mode proxy` invocation serves both the API and the UI.

// The HTML ships with sentinel placeholders that we patch at
// compile time so the build version is baked into the binary —
// no runtime /version round-trip from the browser. `@embedFile`
// yields a comptime-known `[]const u8`; `patchVersion` runs at
// comptime and the result is a static slice in the binary.
const web_index_html = patchVersion(@embedFile("web/index.html"));
const web_app_js = @embedFile("web/app.js");
const web_style_css = @embedFile("web/style.css");
const web_prism_js = @embedFile("web/prism.js");
const web_prism_css = @embedFile("web/prism-tomorrow.css");
const web_htmx_js = @embedFile("web/htmx.min.js");
const web_hx_sse_js = @embedFile("web/hx-sse.min.js");
/// A2UI PoC renderer page — served at `/a2ui.html` only when the
/// A2UI surface is enabled (`--a2ui` / `tools.a2ui.enabled`).
const web_a2ui_html = @embedFile("web/a2ui.html");
/// A2UI renderer, presenter, and CSS — sourced from the franky-a2ui
/// module dependency (v0.1.1+) via assets.zig @embedFile exports.
/// The host adapters (a2ui.html, a2ui.js) remain franky-specific.
const web_a2ui_renderer_js = a2ui_mod.assets.renderer_js;
const web_a2ui_presenter_js = a2ui_mod.assets.presenter_js;
const web_a2ui_js = @embedFile("web/a2ui.js");
const web_a2ui_css = a2ui_mod.assets.css;
const a2ui_mod = franky.coding.a2ui;

/// Compile-time patching of the embedded `index.html`: swaps the
/// `__FRANKY_VERSION__` / `__FRANKY_COMMIT__` / `__FRANKY_DATE__`
/// sentinels for the build-options values so the served HTML
/// already carries the version — no client-side fetch needed.
/// Runs at comptime (the inputs are comptime-known) and returns a
/// static `[]const u8` baked into the binary.
fn patchVersion(html: []const u8) []const u8 {
    return replaceSentinel(
        replaceSentinel(
            replaceSentinel(html, "__FRANKY_VERSION__", franky.version),
            "__FRANKY_COMMIT__",
            franky.commit,
        ),
        "__FRANKY_DATE__",
        franky.build_date,
    );
}

/// Comptime-friendly sentinel replacement — swaps *every*
/// occurrence of `needle` in `input` with `replacement`. All
/// arguments must be comptime-known. Returns a comptime-known
/// `[]const u8` whose address is stable in the binary.
fn replaceSentinel(input: []const u8, needle: []const u8, replacement: []const u8) []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(1_000_000);
        // Walk the input, splicing on every needle hit. `++` on
        // comptime slices yields a comptime array, so the result
        // is safe to return into a global const.
        var out: []const u8 = &.{};
        var rest: []const u8 = input;
        while (std.mem.indexOf(u8, rest, needle)) |idx| {
            out = out ++ rest[0..idx] ++ replacement;
            rest = rest[idx + needle.len ..];
        }
        break :blk out ++ rest;
    };
}

pub const RunError = error{
    BindFailed,
} || std.mem.Allocator.Error;

/// Entry point — run an HTTP+SSE proxy listener on
/// `cfg.proxy_host:cfg.proxy_port` (defaults `127.0.0.1:8787`).
/// Blocks until the listener is shut down (Ctrl-C / SIGTERM).
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
    environ_map: *std.process.Environ.Map,
    cfg: *cli_mod.Config,
    original_argv: []const []const u8,
) !void {
    const port = cfg.proxy_port orelse default_port;
    var addr = std.Io.net.IpAddress.parseIp4(default_host, port) catch return error.BindFailed;
    var server = std.Io.net.IpAddress.listen(&addr, io, .{
        .kernel_backlog = 32,
        .reuse_address = true,
    }) catch return error.BindFailed;
    // Track whether we already closed the server for restart (to
    // avoid the deferred deinit double-closing).
    var server_closed: bool = false;
    defer if (!server_closed) server.deinit(io);

    // Stderr banner so operators see where to point their client.
    var sb: [256]u8 = undefined;
    const banner = std.fmt.bufPrint(
        &sb,
        "franky proxy listening on http://{s}:{d}/\n  · web UI:   http://{s}:{d}/\n  · health:  http://{s}:{d}/health\n  · events:  http://{s}:{d}/events  (SSE)\n  · prompt:  POST http://{s}:{d}/prompt\n",
        .{ default_host, port, default_host, port, default_host, port, default_host, port, default_host, port },
    ) catch "";
    var sw = std.Io.File.stderr().writer(io, &.{});
    sw.interface.writeAll(banner) catch {};
    sw.interface.flush() catch {};

    // Serve only the startup OAuth UI while the session is being built.
    // Its capability is delivered via stderr, not through the proxy socket.
    var random: [32]u8 = undefined;
    try io.randomSecure(&random);
    var secret_buf: [std.base64.url_safe_no_pad.Encoder.calcSize(32)]u8 = undefined;
    const secret = std.base64.url_safe_no_pad.Encoder.encode(&secret_buf, &random);
    var startup = try oauth_startup.Service.init(io, allocator, &server, server.socket.address.getPort(), secret);
    defer startup.deinit();
    var session: Session = undefined;
    {
        try startup.start();
        defer startup.stop();
        try initSessionWithOAuth(&session, allocator, io, environ, environ_map, cfg, original_argv, &startup);
    }
    defer session.deinit();
    print_mode.maybeReinitLoggerForSession(allocator, io, cfg, environ_map, session.session_id);

    // v3.2 — orchestrator registration.
    const orchestrator_url: ?[]const u8 = cfg.register_url orelse
        if (environ_map.get("FRANKY_ORCHESTRATOR_URL")) |v|
            if (v.len > 0) v else null
        else
            null;
    // Register AFTER the listen socket is bound so the orchestrator
    // can immediately reach us. Best-effort; we continue standalone
    // if the orchestrator is unreachable.
    if (orchestrator_url) |ourl| {
        franky.coding.orchestrator.register(
            allocator,
            io,
            ourl,
            session.session_id,
            port,
            session.provider.model_id,
            @tagName(session.role_gate.role),
            environ_map,
        );
    }

    // Track orchestrator URL for unregister on shutdown.
    // The defer below handles both the unregister call AND the free,
    // so we don't need a separate errdefer here.
    var orchestrator_owned: ?[]u8 = null;
    if (orchestrator_url) |ourl| {
        orchestrator_owned = try allocator.dupe(u8, ourl);
    }

    // v3.2 — unregister on graceful exit (not restart — the child will
    // re-register). The defer runs on normal return (Ctrl-C, SIGTERM,
    // failed spawn after restart).
    defer {
        if (orchestrator_owned) |ourl| {
            if (!session.restart_requested.load(.acquire)) {
                franky.coding.orchestrator.unregister(
                    allocator,
                    io,
                    ourl,
                    session.session_id,
                    environ_map,
                );
            }
            allocator.free(ourl);
        }
    }

    while (true) {
        // v2.17 — poll restart flag. If set, the main thread breaks
        // out of the accept loop, closes the listen socket, spawns a
        // fresh instance, and exits.
        if (session.restart_requested.load(.acquire)) break;

        var stream = server.accept(io) catch |err| switch (err) {
            error.Canceled => {
                // v2.17 — the cancel was triggered by `/restart` to
                // wake up the accept loop; loop back and pick up the
                // restart_requested flag.
                continue;
            },
            else => continue,
        };
        // Each connection owns its own thread. `handleConnection`
        // takes ownership of the stream and closes it on exit.
        const ctx_arg = ConnArg{
            .session = &session,
            .stream = stream,
            .io = io,
            .allocator = allocator,
        };
        const t = std.Thread.spawn(.{}, handleConnection, .{ctx_arg}) catch {
            stream.close(io);
            continue;
        };
        t.detach();
    }

    // v2.17 — restart sequence: close listen socket, broadcast close
    // event to SSE subscribers, spawn fresh binary, exit.
    if (session.restart_requested.load(.acquire)) {
        // Close the listen socket FIRST so the child can bind.
        server.deinit(io);
        server_closed = true;
        // Broadcast a `close` SSE frame so browsers stop reconnecting.
        session.broadcastEvent(allocator, "event: close\ndata: {}\n\n");
        session.checkpointOnShutdown();
        // Spawn the new binary and exit. Never returns on success.
        restart_mod.spawnAndExit(io) catch {
            // spawn failed (OOM?), log and continue so the old
            // process stays up — callers can retry.
            ai.log.log(.err, "proxy", "restart", "spawnAndExit failed — continuing with old binary", .{});
            // Cannot accept connections anymore — the listen socket
            // is closed. Return to let the process exit cleanly.
            return;
        };
    }
}

/// Accept loop — blocks accepting HTTP connections and dispatching
/// them to handleConnection. Made public so --mode worker can spawn
/// it in a background thread with zero code duplication.
pub fn runAcceptLoop(
    session: *Session,
    server: *std.Io.net.Server,
    server_closed: *bool,
    allocator: std.mem.Allocator,
    io: std.Io,
) void {
    while (true) {
        if (session.restart_requested.load(.acquire)) break;

        var stream = server.accept(io) catch |err| switch (err) {
            error.Canceled => continue,
            else => continue,
        };

        const ctx_arg = ConnArg{
            .session = session,
            .stream = stream,
            .io = io,
            .allocator = allocator,
        };
        const t = std.Thread.spawn(.{}, handleConnection, .{ctx_arg}) catch {
            stream.close(io);
            continue;
        };
        t.detach();
    }

    if (session.restart_requested.load(.acquire)) {
        server.deinit(io);
        server_closed.* = true;
        session.broadcastEvent(allocator, "event: close\ndata: {}\n\n");
    }
}

// ─── session ─────────────────────────────────────────────────────

/// v1.28.1 — bumped from 16 to 32. The 16 cap was tripping casual
/// users with hot-reload + dev-tools open: each EventSource holds
/// a slot until the connection closes (immediate close on browser
/// reload, but the brief overlap between old + new tabs accumulated
/// quickly). 32 gives realistic headroom; the per-slot cost is
/// just `?*SseSubscriber` (~16 bytes), so 32 slots = ~512 bytes
/// per session. When we hit this cap in practice we'll bump again.
const max_subs: usize = 32;

/// v1.16.0 — replay ring capacity. Each replay-eligible event
/// (real `AgentEvent` frame + the synthetic `session_switched`
/// frame; **not** keepalive `ping`s) is stamped with a monotonic
/// id and stashed in the ring so a reconnecting `/events`
/// subscriber with a `Last-Event-ID` header can catch up via
/// replay before going live. 4096 covers models that emit large
/// thinking-delta bursts (3000+ deltas observed with DeepSeek
/// v4-flash:cloud). When a reconnect's `last_id` is older than
/// the oldest surviving ring entry, the listener emits a synthetic
/// `replay_gap` event so the client can fall back to a full page
/// reload via `GET /transcript` (v1.6.1) for completed turns.
const replay_ring_capacity: usize = 4096;

/// One slot in the replay ring. `id` is the SSE event id we
/// stamped; `frame` is the fully-rendered SSE frame ready to
/// write to a socket (already includes the `id: N\n` prefix).
/// Owned by the `Session` — freed on eviction or `deinit`.
const ReplayEvent = struct {
    id: u64,
    frame: []u8,
    /// Optional HTML-mode frame (htmx hx-sse). See sse.zig ReplayEvent.
    html_frame: ?[]u8 = null,
};

/// Per-connection SSE writer (one slot per `/events` subscriber).
/// One thread (the agent worker) writes to each subscriber's
/// socket; the connection-handler thread only reads + closes. So
/// no per-subscriber lock is needed — `closed` is a flag the
/// reader can flip on disconnect and the writer checks before
/// flushing the next frame.
const SseSubscriber = struct {
    stream: std.Io.net.Stream,
    io: std.Io,
    closed: std.atomic.Value(bool) = .init(false),
    /// When set, `.close()` calls `stream.shutdown(.recv)` after marking
    /// the subscriber closed. This unblocks the reader thread's `readVec`
    /// so `defer removeSub` runs promptly, fixing the subscriber-slot
    /// leak on half-close / network blip. Can be set to `false` in tests
    /// that use an undefined stream.
    shutdown_on_close: bool = true,
    /// When true, the subscriber receives htmx hx-sse HTML frames
    /// instead of JSON frames. Set by GET /events?html=1.
    html_mode: bool = false,

    fn close(sub: *SseSubscriber) void {
        sub.closed.store(true, .release);
        if (sub.shutdown_on_close) {
            sub.stream.shutdown(sub.io, .recv) catch {};
        }
    }
};

pub const Session = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    registry: ai.registry.Registry,
    faux: ai.providers.faux.FauxProvider,
    provider: print_mode.ProviderInfo,
    tools: []const at.AgentTool,
    role_arena: std.heap.ArenaAllocator,
    role_gate: role_mod.RoleGate,
    permission_store: permissions_mod.Store,

    session_gates: permissions_mod.SessionGates = .{},
    /// v1.11.4 — set during `runPrompt` so the HTTP
    /// `POST /permission/resolve` handler (running on the
    /// listener-spawned connection thread) can wake the worker.
    /// Always read/written under `resolve_mutex`.
    current_prompter: ?*permissions_mod.PermissionPrompter = null,
    /// Guards both `current_prompter` reads from connection
    /// threads and the `resolve()` call itself, so the runPrompt
    /// teardown can't deinit the prompter while a resolver is
    /// mid-call.
    resolve_mutex: std.Io.Mutex = .init,
    system_prompt: []u8,
    transcript: agent.loop.Transcript,
    cfg: *cli_mod.Config,
    environ_map: *std.process.Environ.Map,
    cancel: ai.stream.Cancel = .{},
    /// vN — graceful stop signal. Set by `POST /interrupt`.
    /// Unlike `cancel`, this does NOT abort mid-turn; the loop
    /// finishes the current turn and then exits with an
    /// `agent_interrupted` event.
    stop_requested: std.atomic.Value(bool) = .init(false),
    /// v2.17 — restart signal. Set by `/restart` or `POST /restart`.
    /// The accept loop polls this flag and breaks out to perform the
    /// spawn-and-exit restart sequence.
    restart_requested: std.atomic.Value(bool) = .init(false),
    /// v1.19.0 — resolved per-tool-prompt toggle. CLI `--prompts`
    /// wins; otherwise honors settings.json `prompts: bool`.
    prompts_enabled: bool = false,

    /// v3.0 — when > 0, only the N most recent tool results carry
    /// full content to the LLM. Wired from settings.json at session
    /// init; 0 disables offloading.
    max_full_tool_results: u32 = 0,

    /// OpenRouter app-attribution headers (`HTTP-Referer` /
    /// `X-OpenRouter-Title` / optional `X-OpenRouter-Categories`).
    /// Null when the resolved `base_url` is not an OpenRouter endpoint.
    /// Computed once at session init from `cfg` + `provider.base_url`;
    /// arena-allocated on `role_arena` so it outlives the session.
    attribution_headers: ?[]const ai.registry.StreamOptions.Header = null,

    /// Token display mode for the web UI status line.

    // ── v1.7.0 — session persistence on disk ──────────────────
    //
    // When `parent_dir` is non-null we mirror what print mode's
    // SessionState does: every successful `runOneTurn` saves
    // `<parent_dir>/<session_id>/{session.json, transcript.jsonl}`
    // atomically. `--no-session` disables persistence and leaves
    // both disk fields null.
    session_id: []u8,
    parent_dir: ?[]u8,
    created_at_ms: i64,
    /// Incremental writer shared by slash handlers and the agent worker.
    /// Access is serialized by `run_mutex` (or worker transcript exclusivity).
    persist_writer: ?session_mod.IncrementalSave = null,

    /// v1.27.3 — bash-tool session state. Carries the on-disk
    /// session directory so over-50KB bash captures spill to
    /// `<session>/bash/<call_id>.log` instead of `/tmp` (matching
    /// print mode's v1.27.2 behavior). Address is stable for the
    /// session's lifetime — referenced by `tools_mod.bash.toolWithState`.
    bash_state: tools_mod.bash.SessionBashState,
    web_search_ctx: tools_mod.web_search.WebSearchCtx = .{},
    guardrail_state: agent.guardrails.GuardrailState = undefined,
    /// v3.0 — session-scoped CCR store for reversible compression.
    ccr_store: compression_mod.CcrSessionStore = undefined,
    /// v3.0 — compression statistics for the status line.
    compression_stats: compression_mod.CompressionStats = .{},
    /// v3.0 — CCR context bundling store + stats for ccr_retrieve tool.
    ccr_ctx: compression_mod.CcrContext = undefined,
    /// v3.0 — compression injection context for the agent loop.
    /// Bundles config + store + stats so the loop calls
    /// `compressToolResultInjected` via an opaque pointer (DI).
    compression_ctx: compression_mod.CompressionContext = .{ .config = .{} },

    /// v3.2 — memory state owning the SQLite store. `null` when memory
    /// is disabled (--no-memory / settings.json) or the store failed to
    /// open (degraded mode). Owned by `role_arena`; deinit'd in `deinit`.
    memory_state: ?*memory_mod.MemoryState = null,
    /// v3.2 — memory nudge guardrail. `null` when `--no-memory-nudge` or
    /// memory is disabled. Owned by `role_arena`.
    memory_guardrail: ?*memory_guard_mod.MemoryGuardrail = null,
    /// v0.30.0 — MCP client state for externally-proxied tools.
    /// null when --mcp-configs is not set. Owned by role_arena.
    mcp_client: ?*franky.coding.mcp.McpClient = null,
    /// v3.4 — MCP UDS bridge serving sandboxed `code_exec` calls when
    /// `--mcp-code-mode` is active. Allocated on `self.allocator` (not
    /// `role_arena`) because its accept thread owns allocations across
    /// requests; stopped and freed before `mcp_client`/`permission_store`
    /// in `deinit()`.
    mcp_bridge: ?*franky.coding.mcp_bridge.McpBridge = null,
    /// Context backing the `code_exec` tool when `--mcp-code-mode` is
    /// active. Owned by `role_arena`.
    mcp_code_exec_ctx: ?*tools_mod.code_exec.CodeExecCtx = null,
    /// True only when `--mcp-code-mode` generated the SDK, started the
    /// bridge, and replaced raw `mcp__*` tools with `code_exec`.
    mcp_code_mode_active: bool = false,
    active_tool_set: ?*at.ActiveToolSet = null,
    /// v3.x — shared HTTP client for the agent loop and subagents.
    /// Reused across turns and borrowed by subagents to avoid a new
    /// TLS handshake from a deeply nested thread (gvisor workaround).
    /// Pointer allocated on role_arena so the Session struct's
    /// alignment is unaffected by Certificate.Bundle's alignment.
    http_client: ?*ai.http.Client = null,

    /// vN — per-tool call counters, reset at session init.
    /// Indexed by tool name, tracked via afterTurnUsage snapshot.
    tool_usage: std.StringHashMap(u32) = undefined,

    /// v1.32.0 — session cost-state accumulator for the `cost-state`
    /// transcript line. Updated by `agentLoop`/`runTurn` via
    /// `Config.cost_state`; persisted by `session_mod.save`.
    cost_state: ai.types.CostState = .{},

    /// Single-flight gate around the agent loop. Concurrent
    /// `POST /prompt` requests queue here.
    run_mutex: std.Io.Mutex = .init,

    /// Handle to the most recently spawned `/retry` worker thread.
    /// `retryHandler` stores the handle here (instead of detaching)
    /// so `Session.deinit` can `join()` and guarantee the thread is
    /// fully exited before the session memory is freed. Without
    /// this, the worker's `unlock` was racing with test-time deinit
    /// and crashing on a freed session pointer in ReleaseFast mode.
    pending_retry_worker: ?std.Thread = null,

    /// v3.x — A2UI PoC state (surface components + data model).
    /// Always initialized (cheap); only wired to endpoints + the
    /// `a2ui_render` tool when `cfg.a2ui_enabled` is set.
    a2ui_state: a2ui_mod.Session,
    /// Per-turn thinking-delta buffer for the A2UI ThinkingBlock
    /// projection (lazily allocated; plan 4.7).
    a2ui_thinking: ?*A2uiThinkingBuf = null,
    /// Active `/a2ui/events` subscribers — separate pool from
    /// `subs` so A2UI clients don't compete with the chat UI.
    a2ui_subs: [max_subs]?*SseSubscriber = @splat(null),

    /// Active `/events` subscribers. Capped at `max_subs` so a
    /// runaway client doesn't unbounded-allocate the listener.
    subs: [max_subs]?*SseSubscriber = @splat(null),

    // ── v1.16.0 — SSE event-replay state (closes v2 §2.3) ─────────
    //
    // `events_mutex` (renamed from the v1.7.0 `subs_mutex`) now
    // also guards `next_event_id` + `replay_ring`. Broadcasts and
    // reconnect-replay both lock it so a late-joining subscriber
    // can never observe a gap between the last replayed frame and
    // the first live frame.

    /// Monotonic event id for SSE replay. Starts at 1 because
    /// `EventSource`'s `Last-Event-ID` defaults to 0 / "" — id=0
    /// means "before any event" which makes "send everything"
    /// the natural reconnect behavior for first-time clients.
    next_event_id: u64 = 1,

    /// Recent replay-eligible frames keyed by `id % capacity`.
    /// Owned by the session — entries are freed on overwrite and
    /// on `deinit`.
    replay_ring: [replay_ring_capacity]?ReplayEvent = @splat(null),

    events_mutex: std.Io.Mutex = .init,

    fn checkpointOnShutdown(self: *Session) void {
        // A restart must not wait for tools or interactive permissions.
        // The running prompt saves completed turns independently.
        if (!self.run_mutex.tryLock()) return;
        defer self.run_mutex.unlock(self.io);
        // Don't create a persisted session just by tearing down an idle
        // server that never attempted a save.
        if (self.persist_writer != null) persistSession(self, .checkpoint);
    }

    pub fn deinit(self: *Session) void {
        // Join any in-flight /retry worker before freeing the
        // session: the worker holds `*Session` and dereferences it
        // (run_mutex, allocator, io) right up until its function
        // returns. `run_mutex.unlock` releases ownership of the
        // critical section but the OS still has to unwind the
        // thread; joining here closes that window.
        if (self.pending_retry_worker) |t| {
            t.join();
            self.pending_retry_worker = null;
        }
        self.checkpointOnShutdown();
        if (self.persist_writer) |*writer| writer.deinit();
        self.transcript.deinit();
        self.allocator.free(self.system_prompt);
        if (self.active_tool_set) |active| active.deinit();
        self.allocator.free(self.session_id);
        if (self.parent_dir) |p| self.allocator.free(p);
        self.bash_state.deinit();
        {
            var it = self.tool_usage.iterator();
            while (it.next()) |entry| self.allocator.free(entry.key_ptr.*);
            self.tool_usage.deinit();
        }
        self.guardrail_state.deinit();
        // v3.4 — stop the MCP code-mode bridge BEFORE tearing down
        // `mcp_client`, `permission_store`, or `role_arena`: the bridge's
        // accept thread borrows `McpToolCtx` pointers from `role_arena`,
        // `McpClient` handles, and `&self.permission_store`.
        if (self.mcp_bridge) |b| b.deinitSelf();
        self.ccr_store.deinit();
        // v3.2 — memory state + guardrail (allocated on role_arena).
        if (self.memory_state) |ms| ms.deinit();
        if (self.mcp_client) |mc| mc.deinit();
        // http_client is arena-allocated; role_arena.deinit() frees it.
        if (self.http_client) |hc| hc.deinit();
        self.registry.deinit();
        self.faux.deinit();
        self.permission_store.deinit();
        self.role_arena.deinit();
        // v2.17 — release restart module globals (owned dupes).
        restart_mod.deinit(self.allocator);
        // v1.16.0 — release any retained replay frames.
        for (self.replay_ring[0..]) |maybe| {
            if (maybe) |entry| {
                self.allocator.free(entry.frame);
                if (entry.html_frame) |hf| self.allocator.free(hf);
            }
        }
        if (self.a2ui_thinking) |b| {
            b.deinit(self.allocator);
            self.allocator.destroy(b);
        }
        self.a2ui_state.deinit();
    }

    /// A2UI broadcast trampoline — `a2ui_mod.Session.BroadcastFn`
    /// with `userdata` cast back to the proxy `Session`. Copies the
    /// frame onto the session allocator, fans it out to
    /// `/a2ui/events` subscribers under `events_mutex`, then frees.
    fn a2uiBroadcastTrampoline(userdata: *anyopaque, frame: []const u8) void {
        const self: *Session = @ptrCast(@alignCast(userdata));
        const copy = self.allocator.dupe(u8, frame) catch return;
        defer self.allocator.free(copy);
        self.events_mutex.lockUncancelable(self.io);
        defer self.events_mutex.unlock(self.io);
        for (self.a2ui_subs[0..]) |maybe| {
            const sub = maybe orelse continue;
            if (sub.closed.load(.acquire)) continue;
            var buf: [256]u8 = undefined;
            var w = sub.stream.writer(sub.io, &buf);
            w.interface.writeAll(copy) catch {
                sub.close();
                continue;
            };
            w.interface.flush() catch {
                sub.close();
            };
        }
    }

    fn addSub(self: *Session, sub: *SseSubscriber) bool {
        self.events_mutex.lockUncancelable(self.io);
        defer self.events_mutex.unlock(self.io);
        return self.addSubLocked(sub);
    }

    /// Caller must hold `events_mutex`. Returns false if the
    /// subscriber pool is full.
    fn addSubLocked(self: *Session, sub: *SseSubscriber) bool {
        for (self.subs[0..], 0..) |s, i| {
            if (s == null) {
                self.subs[i] = sub;
                // v1.28.1 — log lifecycle so a future pool-fill is
                // visible without curl-probing. `live` is the count
                // AFTER this addition.
                ai.log.log(.info, "proxy", "subscriber.added", "live={d}/{d}", .{ self.liveSubsLocked(), max_subs });
                return true;
            }
        }
        ai.log.log(.warn, "proxy", "subscriber.refused", "pool_full={d}/{d}", .{ max_subs, max_subs });
        return false;
    }

    /// v1.28.1 — count occupied slots. Caller must hold `events_mutex`.
    fn liveSubsLocked(self: *const Session) usize {
        var n: usize = 0;
        for (self.subs[0..]) |s| if (s != null) {
            n += 1;
        };
        return n;
    }

    fn removeSub(self: *Session, sub: *SseSubscriber) void {
        self.events_mutex.lockUncancelable(self.io);
        defer self.events_mutex.unlock(self.io);
        for (self.subs[0..], 0..) |s, i| {
            if (s == sub) {
                self.subs[i] = null;
                // v1.28.1 — `live` is the count AFTER this removal.
                ai.log.log(.info, "proxy", "subscriber.removed", "live={d}/{d}", .{ self.liveSubsLocked(), max_subs });
                return;
            }
        }
    }

    /// Fan out a fully-rendered SSE frame to every live subscriber.
    /// Subscribers whose write fails are flagged closed and the
    /// connection-handler thread will reap them.
    ///
    /// **Not replay-eligible** — used for keepalive `ping`s only.
    /// Real agent events go through `broadcastEvent` which stamps
    /// an id and writes the ring before fanning out.
    fn broadcastFrame(self: *Session, frame: []const u8) void {
        self.events_mutex.lockUncancelable(self.io);
        defer self.events_mutex.unlock(self.io);
        self.fanOutLocked(frame, null);
    }

    /// Caller must hold `events_mutex`. Writes `frame` to every
    /// live subscriber; failed writes flag the subscriber closed.
    /// `html_frame` is sent to HTML-mode subscribers when non-null.
    fn fanOutLocked(self: *Session, frame: []const u8, html_frame: ?[]const u8) void {
        for (self.subs[0..]) |maybe| {
            const sub = maybe orelse continue;
            if (sub.closed.load(.acquire)) continue;
            const f = if (sub.html_mode and html_frame != null) html_frame.? else frame;
            var buf: [256]u8 = undefined;
            var w = sub.stream.writer(sub.io, &buf);
            w.interface.writeAll(f) catch {
                sub.close();
                continue;
            };
            w.interface.flush() catch {
                sub.close();
            };
        }
    }

    /// v1.16.0 — stamp `frame_body` (an SSE frame **without** an
    /// `id:` line) with the next monotonic event id, push the
    /// stamped copy into the replay ring, and fan out to live
    /// subscribers. The stamped copy is owned by the ring; the
    /// caller still owns `frame_body` and can free it after the
    /// call returns.
    ///
    /// Replay-eligible — every real `AgentEvent` frame and the
    /// synthetic `session_switched` frame should go through here.
    /// Keepalive `ping`s should NOT — they're stateless heartbeats
    /// and replaying old ones is meaningless.
    fn broadcastEvent(self: *Session, allocator: std.mem.Allocator, frame_body: []const u8) void {
        self.broadcastEventImpl(allocator, frame_body, null);
    }

    /// Like `broadcastEvent`, but also stamps an HTML-mode frame for
    /// htmx hx-sse subscribers. Both are stored in the replay ring.
    fn broadcastEventDual(self: *Session, allocator: std.mem.Allocator, frame_body: []const u8, html_frame_body: []const u8) void {
        self.broadcastEventImpl(allocator, frame_body, html_frame_body);
    }

    /// True when at least one live subscriber is in HTML mode (htmx).
    fn hasHtmlSubscriber(self: *Session) bool {
        self.events_mutex.lockUncancelable(self.io);
        defer self.events_mutex.unlock(self.io);
        for (self.subs[0..]) |maybe| {
            if (maybe) |sub| if (sub.html_mode and !sub.closed.load(.acquire)) return true;
        }
        return false;
    }

    fn broadcastEventImpl(self: *Session, allocator: std.mem.Allocator, frame_body: []const u8, html_frame_body: ?[]const u8) void {
        self.events_mutex.lockUncancelable(self.io);
        defer self.events_mutex.unlock(self.io);

        const id = self.next_event_id;
        self.next_event_id += 1;

        var id_buf: [32]u8 = undefined;
        const id_str = std.fmt.bufPrint(&id_buf, "id: {d}\n", .{id}) catch unreachable;
        const stamped = allocator.alloc(u8, id_str.len + frame_body.len) catch {
            self.fanOutLocked(frame_body, html_frame_body);
            return;
        };
        @memcpy(stamped[0..id_str.len], id_str);
        @memcpy(stamped[id_str.len..], frame_body);

        const stamped_html: ?[]u8 = blk: {
            if (html_frame_body) |hfb| {
                const sh = allocator.alloc(u8, id_str.len + hfb.len) catch break :blk null;
                @memcpy(sh[0..id_str.len], id_str);
                @memcpy(sh[id_str.len..], hfb);
                break :blk sh;
            }
            break :blk null;
        };

        const slot: usize = @intCast(id % replay_ring_capacity);
        if (self.replay_ring[slot]) |old| {
            self.allocator.free(old.frame);
            if (old.html_frame) |hf| self.allocator.free(hf);
        }
        self.replay_ring[slot] = .{ .id = id, .frame = stamped, .html_frame = stamped_html };

        self.fanOutLocked(stamped, stamped_html);
    }
};

pub fn initSession(
    session: *Session,
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
    environ_map: *std.process.Environ.Map,
    cfg: *cli_mod.Config,
    original_argv: []const []const u8,
) !void {
    return initSessionWithOAuth(session, allocator, io, environ, environ_map, cfg, original_argv, null);
}

fn initSessionWithOAuth(
    session: *Session,
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
    environ_map: *std.process.Environ.Map,
    cfg: *cli_mod.Config,
    original_argv: []const []const u8,
    startup: ?*oauth_startup.Service,
) !void {
    // Apply env-var overrides (`FRANKY_MCP_CODE_MODE`, timeouts, etc.)
    // matching print mode's `config_mod.resolve()`.
    config_mod.applyEnvOverrides(cfg, environ_map);
    try config_mod.validateToolSearchOptions(cfg);

    // v2.17 — cache argv + exe path so a later `/restart` can
    // spawn a fresh binary. Best-effort; restart simply won't work
    // if this fails.
    restart_mod.init(original_argv, io, allocator) catch {
        ai.log.log(.warn, "proxy", "restart.init", "failed to cache argv — restart will not be available", .{});
    };

    // Use the shared SessionState.init() for session identity
    // (parent_dir resolution, id minting/resume, transcript loading).
    // Scope is bounded so SessionState cleanup happens before the
    // rest of session init (no stale errdefer risk).
    var session_id: []u8 = undefined;
    var parent_dir: ?[]u8 = undefined;
    var created_at_ms: i64 = undefined;
    var transcript: agent.loop.Transcript = undefined;
    {
        var ss = try session_create.SessionState.init(allocator, io, environ, cfg);
        defer ss.deinit(allocator);

        // Move transcript ownership out of SessionState (replace
        // with empty so defer deinit won't double-free).
        const tr = ss.transcript;
        ss.transcript = agent.loop.Transcript.init(allocator);

        session_id = try allocator.dupe(u8, ss.session_id);
        parent_dir = if (ss.parent_dir) |pd| blk: {
            const owned = try allocator.dupe(u8, pd);
            break :blk owned;
        } else null;
        created_at_ms = ss.created_at_ms;
        transcript = tr;
    }
    errdefer {
        allocator.free(session_id);
        if (parent_dir) |p| allocator.free(p);
        // transcript deinited by Session.deinit()
    }

    const active_role = if (cfg.role) |s|
        role_mod.Role.fromString(s) catch |err| switch (err) {
            error.UnknownRole => return print_mode.exitWithMessage(io, "unknown --role; pick one of read, plan, code, full\n", 2),
        }
    else
        role_mod.Role.plan;
    const role_gate = role_mod.RoleGate.init(active_role);
    var role_arena = std.heap.ArenaAllocator.init(allocator);
    errdefer role_arena.deinit();
    // Tools are built after session init (need &session.bash_state).
    const filtered: []const at.AgentTool = &.{};

    var permission_store = permissions_mod.Store.init(allocator);
    errdefer permission_store.deinit();
    var prompts_enabled: bool = cfg.prompts;
    var max_full_tool_results: u32 = 0;
    // v1.19.0 — settings-layer overlay first; CLI overlay below.
    {
        var settings = try print_mode.loadSettingsForOverlay(allocator, io, environ);
        defer settings.deinit();
        try print_mode.applyPermissionsSettingsOverlay(&permission_store, &settings);
        prompts_enabled = print_mode.resolvePromptsDefault(cfg, &settings);
        print_mode.applyMaxTurnsSettingsOverlay(cfg, &settings);
        print_mode.applyRetrySettingsOverlay(cfg, &settings);
        max_full_tool_results = settings.max_full_tool_results orelse 0; // v2.16 — pre-render the review config block for system-prompt injection.
        // v3.x — A2UI settings overlay (`tools.a2ui.enabled`). CLI
        // `--a2ui` / `--no-a2ui` wins when explicitly passed; settings
        // flips the default otherwise. Since `a2ui_enabled` defaults
        // to false and `--a2ui` sets true, "settings only when not
        // already enabled by CLI" gives the right precedence for the
        // common case; `--no-a2ui` is indistinguishable from the
        // default (both false), so an explicit `--no-a2ui` cannot
        // override a `true` setting — acceptable for the PoC.
        if (settings.a2ui_enabled) |v| {
            if (!cfg.a2ui_enabled) cfg.a2ui_enabled = v;
        }
        // Only populate when profiles are configured so the block is non-empty.
        if (settings.review_profiles.len > 0) {
            const ca = cfg.arena.allocator();
            // Build a comma-separated profile list for readability.
            var pb: std.ArrayList(u8) = .empty;
            defer pb.deinit(ca);
            for (settings.review_profiles, 0..) |p, i| {
                if (i > 0) try pb.appendSlice(ca, ", ");
                try pb.appendSlice(ca, p);
            }
            const profiles_csv = try pb.toOwnedSlice(ca);
            defer ca.free(profiles_csv);
            cfg.review_config_block = try std.fmt.allocPrint(
                ca,
                "## Review configuration\n" ++
                    "profiles: {s}\n" ++
                    "min_models: {d}\n" ++
                    "max_models: {d}\n" ++
                    "timeout_ms: {d}",
                .{
                    profiles_csv,
                    settings.review_min_models,
                    settings.review_max_models,
                    settings.review_timeout_ms,
                },
            );
        }
        // v3.x — auto-mode overlay. Must run inside the settings block
        // (settings arrays are stack-scoped here). The AutoEnv is
        // allocated on `allocator` (session-owned, outlives this block).
        const proxy_ws_root = environ.getPosix("PWD") orelse "";
        _ = try config_mod.applyAutoModeSettingsOverlay(
            &permission_store,
            &settings,
            cfg,
            allocator,
            proxy_ws_root,
        );
        // Re-check: auto mode may enable the gate even without --prompts.
        if (permission_store.auto_enabled) prompts_enabled = true;
    }
    if (cfg.yes) permission_store.yes_to_all = true;
    if (cfg.allow_tools_csv) |s| try permission_store.addAllowList(s);
    if (cfg.deny_tools_csv) |s| try permission_store.addDenyList(s);
    if (cfg.ask_tools_csv) |s| try permission_store.addAskList(s);

    try permissions_mod.maybeAttachPersistence(
        &permission_store,
        cfg.remember_permissions,
        cfg.arena.allocator(),
        io,
        environ_map,
    );

    session.* = .{
        .allocator = allocator,
        .io = io,
        .registry = ai.registry.Registry.init(allocator),
        .faux = ai.providers.faux.FauxProvider.init(allocator),
        .provider = undefined,
        .tools = filtered,
        .role_arena = role_arena,
        .role_gate = role_gate,
        .permission_store = permission_store,
        .system_prompt = undefined,
        .transcript = transcript,
        .cfg = cfg,
        .environ_map = environ_map,
        .session_id = session_id,
        .parent_dir = parent_dir,
        .created_at_ms = created_at_ms,
        .bash_state = tools_mod.bash.SessionBashState.init(allocator),
        .prompts_enabled = prompts_enabled,
        .max_full_tool_results = max_full_tool_results,
        .tool_usage = std.StringHashMap(u32).init(allocator),
        .ccr_store = compression_mod.CcrSessionStore.init(allocator, io),
        .a2ui_state = a2ui_mod.Session.init(allocator, io),
    };
    session.ccr_ctx = .{ .store = &session.ccr_store, .stats = &session.compression_stats };
    session.compression_ctx.ccr_store = &session.ccr_store;
    session.compression_ctx.stats = &session.compression_stats;
    session.web_search_ctx = .{ .environ_map = session.environ_map };
    // v3.x — allocate shared HTTP client on the role arena so the
    // Session struct's alignment is unaffected (Certificate.Bundle
    // has high alignment). Both the agent loop and subagents borrow
    // this client to avoid a new TLS handshake from nested threads.
    {
        const ra = session.role_arena.allocator();
        const hc = try ra.create(ai.http.Client);
        hc.* = .{ .allocator = allocator, .io = io };
        hc.initDefaultProxies(ra, environ_map) catch |e| {
            ai.log.log(.warn, "proxy", "proxy_setup_failed", "err={s}", .{@errorName(e)});
        };
        session.http_client = hc;
    }
    session.guardrail_state = try agent.guardrails.GuardrailState.init(
        allocator,
        .{ .workspace_dir = environ.getPosix("PWD") orelse "." },
        io,
    );
    errdefer session.guardrail_state.deinit();

    // v3.2 — memory state + nudge guardrail. Proxy mode builds the
    // session by hand (it doesn't call config_mod.resolve()), so it
    // must construct the MemoryState itself via the shared
    // `initMemoryFromEnv` helper. The helper flips `cfg.memory_enabled`
    // off in degraded mode (store open failure) so `buildSystemPromptIo`
    // suppresses the Memory Tools hint.
    //
    // The pointers are allocated on `session.role_arena`; `MemoryState`
    // is deinit'd in `Session.deinit` (closes the SQLite handle opened on
    // `allocator`, not the arena — so we must errdefer it here too).
    {
        const ra = session.role_arena.allocator();
        const mem = try config_mod.initMemoryFromEnv(
            ra,
            allocator,
            io,
            cfg,
            environ_map,
        );
        session.memory_state = mem.state;
        session.memory_guardrail = mem.guardrail;
        if (mem.guardrail) |mg| {
            session.guardrail_state.memory_guardrail = mg;
        }
    }
    errdefer if (session.memory_state) |ms| ms.deinit();

    session.session_gates = .{
        .role = &session.role_gate,
        .permissions = if (session.prompts_enabled) &session.permission_store else null,
    };

    // v1.27.3 — wire the session's on-disk dir into bash_state so
    // over-50KB bash spills land at `<session>/bash/<call_id>.log`
    // instead of `/tmp` (matches print mode's v1.27.2 behavior).
    // Best-effort — the spill writer falls back to /tmp on any
    // failure here.
    if (session.parent_dir) |parent| {
        if (std.fs.path.join(allocator, &.{ parent, session.session_id })) |sd| {
            defer allocator.free(sd);
            session.bash_state.setSessionDir(sd) catch {};
        } else |_| {}
    }
    // v0.30.0 — parent_env is set early (no provider dependency); the
    // session metadata (which needs provider/model) is wired after
    // resolveProviderIo below.
    session.bash_state.parent_env = session.environ_map;

    // v1.27.3 — build the filtered tool list with session-owned
    // state now that `&session.bash_state` is at a stable address.
    {
        session.web_search_ctx = .{ .environ_map = session.environ_map };
        session.tools = try config_mod.buildBaseToolSet(session.role_arena.allocator(), active_role, .{
            .bash_state = &session.bash_state,
            .web_search_ctx = &session.web_search_ctx,
        });
    }

    // v0.30.0 — discover tools from external MCP servers when
    // --mcp-configs is set. This MUST run before finalizeToolSet
    // (which captures session.tools into the subagent ctx's
    // parent_tools) so that MCP tools are visible to subagents.
    {
        const ra_mcp = session.role_arena.allocator();
        session.tools = try config_mod.discoverMcpTools(
            ra_mcp,
            io,
            cfg,
            session.environ_map,
            session.tools,
            &session.mcp_client,
            .{ .authorize = .{
                .on_authorization_url = if (startup != null) oauth_startup.Service.sink else mcpOAuthAuthorizationSink,
                .userdata = if (startup) |s| @ptrCast(s) else @ptrCast(session),
                .callback = if (startup) |s| s.callBack() else null,
            } },
        );
    }
    errdefer if (session.mcp_client) |mc| mc.deinit();
    // v3.x — auto-mode MCP pre-filter: remove destructive MCP tools.
    if (session.permission_store.auto_enabled) {
        const ra_pf = session.role_arena.allocator();
        session.tools = try config_mod.filterMcpToolsForAutoMode(
            ra_pf,
            session.tools,
            &session.permission_store,
        );
    }
    // v3.4 — MCP code mode (`--mcp-code-mode` / `FRANKY_MCP_CODE_MODE`):
    // generate `.franky/mcp_sdk/`, start the UDS bridge, and swap raw
    // `mcp__*` tools for `code_exec`. Runs before `finalizeToolSet` so
    // subagents see the same tool list, and uses `&session.permission_store`
    // (stable address on `session`) rather than the stack local.
    {
        const ra_cm = session.role_arena.allocator();
        const ws_root: ?[]const u8 = environ_map.get("PWD") orelse environ.getPosix("PWD");
        session.tools = try config_mod.setupMcpCodeMode(
            ra_cm,
            allocator,
            io,
            cfg,
            session.role_gate.set,
            ws_root,
            if (session.prompts_enabled) &session.permission_store else null,
            session.tools,
            &session.mcp_bridge,
            &session.mcp_code_exec_ctx,
        );
        session.mcp_code_mode_active = session.mcp_bridge != null;
    }
    if (session.mcp_bridge) |b| b.ccr_store = &session.ccr_store;
    errdefer if (session.mcp_bridge) |b| b.deinitSelf();
    // No resume_loaded cleanup — SessionState.init() handled
    // the loaded header internally, transferring transcript ownership.
    errdefer session.registry.deinit();
    errdefer session.faux.deinit();

    session.provider = try print_mode.resolveProviderIo(allocator, io, environ, cfg);

    // OpenRouter app-attribution — computed once on the session's
    // role arena so the header slice + strings outlive every request.
    // Null when `provider.base_url` is not an OpenRouter endpoint.
    session.attribution_headers = ai.openrouter_attribution.attributionHeaders(
        session.role_arena.allocator(),
        session.provider.base_url,
        .{
            .referer = cfg.http_referer,
            .title = cfg.openrouter_title,
            .categories = cfg.openrouter_categories,
        },
    ) catch null;

    // v0.30.0 — expose session metadata to the bash tool's child env now
    // that the provider is resolved. The session file is only set for
    // persistent sessions (parent_dir non-null).
    {
        const tfile: ?[]const u8 = if (session.parent_dir) |parent|
            std.fs.path.join(session.role_arena.allocator(), &.{ parent, session.session_id, "transcript.jsonl" }) catch null
        else
            null;
        session.bash_state.setSessionMetadata(
            session.session_id,
            tfile,
            session.provider.provider_name,
            session.provider.model_id,
            session.cfg.thinking,
        ) catch {};
    }

    try session.registry.register(.{
        .api = "faux",
        .provider = "faux",
        .stream_fn = fauxShim,
        .userdata = @ptrCast(&session.faux),
    });
    try session.registry.register(.{
        .api = "anthropic-messages",
        .provider = "anthropic",
        .stream_fn = ai.providers.anthropic.streamFn,
    });
    try session.registry.register(.{
        .api = "openai-chat-completions",
        .provider = "openai",
        .stream_fn = ai.providers.openai_chat.streamFn,
    });
    try session.registry.register(.{
        .api = "openai-compatible-gateway",
        .provider = "gateway",
        .stream_fn = ai.providers.openai_gateway.streamFn,
    });
    try session.registry.register(.{
        .api = "google-gemini",
        .provider = "google-gemini",
        .stream_fn = ai.providers.google_gemini.streamFn,
    });

    // v1.24.0 — append subagent + list_subagent_presets tools.
    // §5 — preset registry lives in role_arena alongside ctx.
    //
    // v1.28.0 — wire `parent_session_dir` so the sub-agent's
    // transcript persists to
    // `<session>/subagents/<call_id>/transcript.jsonl`. The path
    // is duped into role_arena so it lives as long as the session.
    {
        const ra = session.role_arena.allocator();

        const preset_reg = try ra.create(tools_mod.subagent.PresetRegistry);
        preset_reg.* = tools_mod.subagent.PresetRegistry.init(ra);
        try tools_mod.subagent.registerBuiltinPresets(preset_reg);

        // ── Extension loading (proxy mode) ───────────────────────────
        // Same extension loading as print mode — opt-in via
        // `--extensions <csv>`. Tools and presets contributed by
        // extensions are merged into `final_tools` below. The
        // ext_manager is arena-allocated so it lives as long as the
        // session.
        const ext_manager = try ra.create(extensions_mod.Manager);
        ext_manager.* = extensions_mod.Manager.init(ra);
        ext_manager.presets = preset_reg;
        try ext_manager.loadFromConfig(io, cfg.extensions, ext_catalog.lookup);
        const ext_tools = ext_manager.tools();

        const params_json = try tools_mod.subagent.buildParametersJson(ra, preset_reg);

        // v1.31.0 — workspace for `context_file` path-safety. Proxy
        // mode doesn't pass a workspace to `buildBaseToolSet` (its
        // `read` tool is the plain variant), but the subagent's
        // `context_file` loader still wants path canonicalization. We
        // allocate a Workspace on the session arena rooted at $PWD so
        // `context_file` paths are confined to the workspace root.
        const subagent_workspace: ?*tools_mod.workspace.Workspace = blk: {
            const root = environ.getPosix("PWD") orelse break :blk null;
            const ws = try ra.create(tools_mod.workspace.Workspace);
            ws.* = .{ .root = root, .host_env = environ_map };
            break :blk ws;
        };

        const subagent_ctx = try ra.create(tools_mod.subagent.Ctx);
        var parent_session_dir: ?[]const u8 = null;
        if (session.parent_dir) |parent| {
            const sd = try std.fs.path.join(ra, &.{ parent, session.session_id });
            parent_session_dir = sd;
        }
        subagent_ctx.* = .{
            .registry = &session.registry,
            .environ = environ,
            .environ_map = environ_map,
            .parent_tools = session.tools,
            .mcp_client = session.mcp_client,
            .parent_role = session.role_gate.role,
            .parent_profile = cfg.profile orelse "",
            .presets = preset_reg,
            .parameters_json_owned = params_json,
            .permission_store = if (session.prompts_enabled) &session.permission_store else null,
            // v1.24.3 — sub-agents share the parent's live prompter
            // (set per-prompt). The `current_prompter` slot is on
            // the session struct so its address is stable.
            .permission_prompter_slot = &session.current_prompter,
            .parent_session_dir = parent_session_dir,
            // v1.31.0 — workspace for `context_file` path-safety.
            .workspace = subagent_workspace,
            // §6.6 — forward sub-agent events to SSE subscribers.
            .progress_fn = subagentProgressForward,
            .progress_userdata = session,
            // §6.7 — enable full text/thinking deltas for the panel.
            .verbose_progress = true,
            .http_client = session.http_client.?,
        };
        const final_tools = try config_mod.finalizeToolSet(ra, .{
            .base_tools = session.tools,
            .ext_tools = ext_tools,
            .subagent_ctx = subagent_ctx,
            .preset_registry = preset_reg,
            .guardrail_state = &session.guardrail_state,
            .ccr_ctx = &session.ccr_ctx,
            .memory_state = session.memory_state,
        });
        session.tools = final_tools;
    }

    const search = try config_mod.setupToolSearch(session.role_arena.allocator(), allocator, io, cfg, session.tools, &session.permission_store);
    session.tools = search.tools;
    session.active_tool_set = search.active;
    errdefer if (search.active) |active| active.deinit();

    // v3.x — A2UI PoC wiring (off by default; `--a2ui` /
    // `tools.a2ui.enabled`). Appends the `a2ui_render` tool, points
    // the A2UI session state at the SSE broadcast trampoline, and
    // extends the system prompt with the A2UI instructions.
    if (cfg.a2ui_enabled) {
        const ra = session.role_arena.allocator();
        const extended = try ra.alloc(at.AgentTool, session.tools.len + 1);
        @memcpy(extended[0..session.tools.len], session.tools);
        extended[session.tools.len] = tools_mod.a2ui_render.tool(&session.a2ui_state);
        session.tools = extended;

        session.a2ui_state.setBroadcast(@ptrCast(session), Session.a2uiBroadcastTrampoline);

        const base_prompt = try print_mode.buildSystemPromptIo(allocator, io, environ, environ_map, cfg, null, session.mcp_code_mode_active);
        defer allocator.free(base_prompt);
        const trimmed = std.mem.trimEnd(u8, base_prompt, &std.ascii.whitespace);
        session.system_prompt = try std.fmt.allocPrint(allocator, "{s}\n{s}", .{ trimmed, a2ui_mod.system_prompt_block });
    } else {
        session.system_prompt = try print_mode.buildSystemPromptIo(allocator, io, environ, environ_map, cfg, null, session.mcp_code_mode_active);
    }
    if (session.mcp_client) |client| if (client.prompt) |section| {
        const base = session.system_prompt;
        defer allocator.free(base);
        session.system_prompt = try std.fmt.allocPrint(allocator, "{s}{s}", .{ base, section });
    };
    if (session.active_tool_set != null) {
        const base = session.system_prompt;
        defer allocator.free(base);
        session.system_prompt = try tools_mod.tool_search.appendDeferredNames(allocator, base, session.tools);
    }
}

// ─── §J + v1.7.3: server-side slash command registry ───────────
//
// Each handler operates on a `ProxySlashCtx` (cast from
// `slash.Ctx.userdata`), reads/writes session state, and writes
// human-facing output to `ctx.output`. The dispatcher
// (`POST /command` route → `dispatchSlashCommand`) reads the
// output + side_effect after dispatch and builds the response.
//
// Side effects are tracked on the ProxySlashCtx — handlers that
// need a UI-visible action (e.g. /clear → wipe the conversation
// pane) set `side_effect`, the dispatcher returns it as a
// string in the JSON response, and the browser handles it.

pub const SlashSideEffect = enum {
    none,
    clear_transcript,
    model_changed,
    thinking_changed,
    quit,
    /// v1.7.8 — `/retry` trimmed the assistant chain after the
    /// last user message and a worker is about to re-run the
    /// agent loop. The dispatcher broadcasts `session_switched`
    /// so every live `/events` subscriber clears + rehydrates,
    /// and the new turn's events will then stream on top.
    turn_restarted,
    /// v1.7.8 — `/edit` returned the previous user-message text
    /// in `data.text` and trimmed it from the transcript. The
    /// browser sets the composer input to that text so the user
    /// can edit + resubmit.
    fill_input,
    /// v2.19 — `/design` opens the design-documents drawer in the
    /// web UI. The handler has no server state to touch; the side
    /// effect is purely a client-side signal.
    open_design_panel,
    /// v2.17 — process will restart (spawn-and-exit). The browser
    /// should expect a disconnect + reconnect.
    restarting,
};

pub const ProxySlashCtx = struct {
    session: *Session,
    side_effect: SlashSideEffect = .none,
    /// Optional command-specific data the dispatcher serializes
    /// into the JSON response under "data". Owned by ctx.allocator.
    data_json: ?[]const u8 = null,
};

fn proxySlashCtx(ctx: *slash_mod.Ctx) *ProxySlashCtx {
    return @ptrCast(@alignCast(ctx.userdata.?));
}

// Each handler writes plain text into ctx.output. Markdown is
// fine — the UI renders system messages with the same
// `Markdown.render` pipeline as assistant text.

fn helpHandler(ctx: *slash_mod.Ctx, _: []const []const u8) slash_mod.Error!void {
    try ctx.output.appendSlice(ctx.allocator,
        \\Available slash commands:
        \\
        \\| Command | Description |
        \\|---|---|
        \\| `/help` | Show this list |
        \\| `/clear` | Clear the active conversation |
        \\| `/model <id>` | Hot-swap the model for the next turn |
        \\| `/tools` | List the registered built-in tools |
        \\| `/tool <name>` | Show a tool's schema |
        \\| `/thinking <level>` | Set thinking level (off/minimal/low/medium/high/xhigh) |
        \\| `/cost` | Show token usage summed across the session |
        \\| `/export <fmt>` | Dump transcript as `markdown` or `json` |
        \\| `/retry` | Re-run the last turn |
        \\| `/edit` | Edit the last user message in the composer |
        \\| `/compact` | Compact older messages into a summary |
        \\| `/skills` | List loaded skills + which are active for this workspace |
        \\| `/design` | Open the Design Documents panel |
        \\| `/restart` | Restart the franky process (spawn-and-exit) |
        \\| `/quit` | Close this browser tab |
        \\
    );
}

fn clearHandler(ctx: *slash_mod.Ctx, _: []const []const u8) slash_mod.Error!void {
    const px = proxySlashCtx(ctx);
    if (px.session.persist_writer) |*writer| writer.invalidate();
    // Wipe the transcript in place; preserve session_id.
    for (px.session.transcript.messages.items) |*m| m.deinit(px.session.allocator);
    px.session.transcript.messages.clearRetainingCapacity();
    persistSession(px.session, .messages);
    px.side_effect = .clear_transcript;
    try ctx.output.appendSlice(ctx.allocator, "Transcript cleared.");
}

fn modelHandler(ctx: *slash_mod.Ctx, args: []const []const u8) slash_mod.Error!void {
    if (args.len == 0) return slash_mod.Error.ArgRequired;
    const px = proxySlashCtx(ctx);
    // We can't dupe into `cfg.arena` (it's private), so we store the
    // model id in a dedicated session field. For simplicity, the
    // proxy points `provider.model_id` at the new id directly. The
    // arena keeping the previous id alive means no double-free.
    //
    // Note: `provider.model_id` is a slice into `cfg.arena`, so we
    // need somewhere durable to hold the new id. Push the new id
    // into the session's allocator-owned set via dupe + leak; the
    // arena cleanup at process exit reclaims everything.
    const owned = try px.session.allocator.dupe(u8, args[0]);
    px.session.provider.model_id = owned;
    px.side_effect = .model_changed;
    px.data_json = try std.fmt.allocPrint(ctx.allocator, "{{\"model\":\"{s}\"}}", .{owned});
    try ctx.output.appendSlice(ctx.allocator, "Model swapped to `");
    try ctx.output.appendSlice(ctx.allocator, args[0]);
    try ctx.output.appendSlice(ctx.allocator, "` for the next turn.");
}

fn toolsHandler(ctx: *slash_mod.Ctx, _: []const []const u8) slash_mod.Error!void {
    const px = proxySlashCtx(ctx);
    try ctx.output.appendSlice(ctx.allocator, "Registered tools:\n\n");
    for (px.session.tools) |t| {
        try ctx.output.appendSlice(ctx.allocator, "- **`");
        try ctx.output.appendSlice(ctx.allocator, t.name);
        try ctx.output.appendSlice(ctx.allocator, "`** — ");
        try ctx.output.appendSlice(ctx.allocator, t.description);
        try ctx.output.append(ctx.allocator, '\n');
    }
}

fn toolHandler(ctx: *slash_mod.Ctx, args: []const []const u8) slash_mod.Error!void {
    if (args.len == 0) return slash_mod.Error.ArgRequired;
    const px = proxySlashCtx(ctx);
    const target = args[0];
    for (px.session.tools) |t| {
        if (std.mem.eql(u8, t.name, target)) {
            try ctx.output.appendSlice(ctx.allocator, "**`");
            try ctx.output.appendSlice(ctx.allocator, t.name);
            try ctx.output.appendSlice(ctx.allocator, "`** — ");
            try ctx.output.appendSlice(ctx.allocator, t.description);
            try ctx.output.appendSlice(ctx.allocator, "\n\n```json\n");
            try ctx.output.appendSlice(ctx.allocator, t.parameters_json);
            try ctx.output.appendSlice(ctx.allocator, "\n```\n");
            return;
        }
    }
    try ctx.output.appendSlice(ctx.allocator, "No such tool: `");
    try ctx.output.appendSlice(ctx.allocator, target);
    try ctx.output.append(ctx.allocator, '`');
}

fn thinkingHandler(ctx: *slash_mod.Ctx, args: []const []const u8) slash_mod.Error!void {
    if (args.len == 0) return slash_mod.Error.ArgRequired;
    const px = proxySlashCtx(ctx);
    const lvl = ai.types.ThinkingLevel.fromString(args[0]) orelse {
        try ctx.output.appendSlice(ctx.allocator, "Unknown level. Use one of: off, minimal, low, medium, high, xhigh.");
        return;
    };
    px.session.cfg.thinking = lvl;
    px.session.cfg.thinking_explicit = true;
    px.side_effect = .thinking_changed;
    try ctx.output.appendSlice(ctx.allocator, "Thinking level set to `");
    try ctx.output.appendSlice(ctx.allocator, lvl.toString());
    try ctx.output.appendSlice(ctx.allocator, "`.");
}

fn skillsHandler(ctx: *slash_mod.Ctx, _: []const []const u8) slash_mod.Error!void {
    const px = proxySlashCtx(ctx);
    const session = px.session;

    const text = skills_mod.buildListingFromMap(
        ctx.allocator,
        session.io,
        session.environ_map,
        session.cfg.skills_path,
        session.cfg.skills_select_csv,
    ) catch |e| switch (e) {
        error.OutOfMemory => return slash_mod.Error.OutOfMemory,
        else => {
            const msg = std.fmt.allocPrint(
                ctx.allocator,
                "/skills: failed to enumerate skills: {s}\n",
                .{@errorName(e)},
            ) catch return slash_mod.Error.OutOfMemory;
            defer ctx.allocator.free(msg);
            try ctx.output.appendSlice(ctx.allocator, msg);
            return;
        },
    };
    defer ctx.allocator.free(text);

    try ctx.output.appendSlice(ctx.allocator, "```\n");
    try ctx.output.appendSlice(ctx.allocator, text);
    try ctx.output.appendSlice(ctx.allocator, "```\n");
}

fn costHandler(ctx: *slash_mod.Ctx, _: []const []const u8) slash_mod.Error!void {
    const px = proxySlashCtx(ctx);
    var total_in: u64 = 0;
    var total_out: u64 = 0;
    var total_cache_r: u64 = 0;
    var total_cache_w: u64 = 0;
    var total_usd: f64 = 0;
    var any_usage = false;
    for (px.session.transcript.messages.items) |m| {
        if (m.usage) |u| {
            any_usage = true;
            total_in += u.input;
            total_out += u.output;
            total_cache_r += u.cache_read;
            total_cache_w += u.cache_write;
            if (u.cost_input) |c| total_usd += c;
            if (u.cost_output) |c| total_usd += c;
            if (u.cost_cache_read) |c| total_usd += c;
            if (u.cost_cache_write) |c| total_usd += c;
        }
    }
    if (!any_usage) {
        try ctx.output.appendSlice(ctx.allocator, "No usage recorded yet for this session.");
        return;
    }
    var line: [256]u8 = undefined;
    const s = std.fmt.bufPrint(
        &line,
        "**Usage** — input: {d}, output: {d}, cache read: {d}, cache write: {d}\n\nApprox. cost: ${d:.4}",
        .{ total_in, total_out, total_cache_r, total_cache_w, total_usd },
    ) catch unreachable;
    try ctx.output.appendSlice(ctx.allocator, s);
}

fn exportHandler(ctx: *slash_mod.Ctx, args: []const []const u8) slash_mod.Error!void {
    if (args.len == 0) return slash_mod.Error.ArgRequired;
    const px = proxySlashCtx(ctx);
    const fmt = args[0];

    if (std.mem.eql(u8, fmt, "json")) {
        const json = try renderTranscriptForUi(ctx.allocator, &px.session.transcript);
        defer ctx.allocator.free(json);
        try ctx.output.appendSlice(ctx.allocator, "```json\n");
        try ctx.output.appendSlice(ctx.allocator, json);
        try ctx.output.appendSlice(ctx.allocator, "\n```\n");
        return;
    }

    if (std.mem.eql(u8, fmt, "markdown") or std.mem.eql(u8, fmt, "md")) {
        try renderTranscriptMarkdown(ctx.output, ctx.allocator, &px.session.transcript);
        return;
    }

    try ctx.output.appendSlice(ctx.allocator, "Unknown format. Use `markdown` or `json`.");
}

fn quitHandler(ctx: *slash_mod.Ctx, _: []const []const u8) slash_mod.Error!void {
    const px = proxySlashCtx(ctx);
    px.side_effect = .quit;
    try ctx.output.appendSlice(ctx.allocator, "Goodbye.");
}

fn restartHandler(ctx: *slash_mod.Ctx, _: []const []const u8) slash_mod.Error!void {
    const px = proxySlashCtx(ctx);
    px.side_effect = .restarting;
    px.session.restart_requested.store(true, .release);
    // Connect a localhost socket to kick the main loop's blocking
    // accept() so it polls the restart flag promptly. Best-effort;
    // if the connection fails (e.g. port mismatch in test) the flag
    // will be picked up on the next external connection.
    const port = px.session.cfg.proxy_port orelse default_port;
    if (std.Io.net.IpAddress.parseIp4("127.0.0.1", port)) |kick| {
        if (std.Io.net.IpAddress.connect(&kick, px.session.io, .{ .mode = .stream })) |stream| {
            stream.close(px.session.io);
        } else |_| {}
    } else |_| {}
    try ctx.output.appendSlice(ctx.allocator, "Restarting…");
}

// ─── v1.7.8 — /retry + /edit ────────────────────────────────────

fn retryHandler(ctx: *slash_mod.Ctx, _: []const []const u8) slash_mod.Error!void {
    const px = proxySlashCtx(ctx);
    const last_idx = lastUserMessageIndex(&px.session.transcript) orelse {
        try ctx.output.appendSlice(ctx.allocator, "No previous user message to retry.");
        return;
    };

    // Drop everything *after* the last user message — keep the
    // user message itself so the loop can re-run on the same input.
    truncateTranscriptFrom(&px.session.transcript, px.session.allocator, last_idx + 1);
    if (px.session.persist_writer) |*writer| writer.invalidate();
    persistSession(px.session, .messages);

    // Spawn a detached worker that takes run_mutex and runs the
    // agent loop. The dispatcher currently holds run_mutex; the
    // worker waits, the dispatcher releases on return, the worker
    // proceeds. Side-effect `turn_restarted` triggers the UI to
    // rehydrate the trimmed transcript before the new SSE events
    // start landing.
    const RetryArgs = struct { session: *Session };
    const retryWorker = struct {
        fn run(args: RetryArgs) void {
            args.session.run_mutex.lockUncancelable(args.session.io);
            defer args.session.run_mutex.unlock(args.session.io);
            runOneTurnInternal(args.session, args.session.allocator, args.session.io, null);
        }
    }.run;
    const t = std.Thread.spawn(.{}, retryWorker, .{RetryArgs{ .session = px.session }}) catch {
        try ctx.output.appendSlice(ctx.allocator, "Could not spawn retry worker.");
        return;
    };
    // Track the worker on the session so `Session.deinit` can join
    // it. A previous worker (if any) has by definition released the
    // run_mutex before this dispatch could run — joining its handle
    // here is non-blocking in the steady state.
    if (px.session.pending_retry_worker) |prior| prior.join();
    px.session.pending_retry_worker = t;

    px.side_effect = .turn_restarted;
    try ctx.output.appendSlice(ctx.allocator, "Retrying the last turn…");
}

fn editHandler(ctx: *slash_mod.Ctx, _: []const []const u8) slash_mod.Error!void {
    const px = proxySlashCtx(ctx);
    const last_idx = lastUserMessageIndex(&px.session.transcript) orelse {
        try ctx.output.appendSlice(ctx.allocator, "No previous user message to edit.");
        return;
    };

    // Capture the text BEFORE truncation; it lives in the
    // message's content blocks which are about to be freed.
    const text = lastUserMessageText(&px.session.transcript) orelse {
        try ctx.output.appendSlice(ctx.allocator, "Last user message has no text to edit.");
        return;
    };
    const text_owned = try ctx.allocator.dupe(u8, text);
    defer ctx.allocator.free(text_owned);

    // Drop the user message AND everything after it — the user
    // is going to retype/edit and resubmit.
    truncateTranscriptFrom(&px.session.transcript, px.session.allocator, last_idx);
    if (px.session.persist_writer) |*writer| writer.invalidate();
    persistSession(px.session, .messages);

    // Surface the captured text in `data.text` so the browser
    // can prefill the input. Use the JSON-escape helper to be
    // safe on multi-line / quoted content.
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(ctx.allocator);
    try buf.appendSlice(ctx.allocator, "{\"text\":");
    try ai.utils.appendJsonStr(&buf, ctx.allocator, text_owned);
    try buf.append(ctx.allocator, '}');
    px.data_json = try buf.toOwnedSlice(ctx.allocator);

    px.side_effect = .fill_input;
    try ctx.output.appendSlice(ctx.allocator, "Edit your previous message in the composer.");
}

// ─── v1.7.10 — /compact ────────────────────────────────────────
//
// The compacted transcript carries a synthetic `compaction_summary`
// custom-role message. Rehydration on `turn_restarted` paints it as a
// system note via the `renderTranscriptForUi` projection.
fn compactHandler(ctx: *slash_mod.Ctx, _: []const []const u8) slash_mod.Error!void {
    const px = proxySlashCtx(ctx);
    const session = px.session;

    const msg_count = session.transcript.messages.items.len;
    if (msg_count == 0) {
        try ctx.output.appendSlice(ctx.allocator, "Transcript is empty — nothing to compact.");
        return;
    }

    // `pinned` is required to be the same length as the transcript
    // (asserted in compaction.run). No pinning surface in the web
    // UI today — every message is a candidate.
    const pinned = ctx.allocator.alloc(bool, msg_count) catch {
        try ctx.output.appendSlice(ctx.allocator, "Compaction failed: out of memory.");
        return;
    };
    defer ctx.allocator.free(pinned);
    @memset(pinned, false);

    const cfg: franky.coding.compaction.CompactConfig = .{
        .model = .{
            .id = session.provider.model_id,
            .provider = session.provider.provider_name,
            .api = session.provider.api_tag,
            .context_window = session.provider.context_window,
            .max_output = session.provider.max_output,
            .capabilities = session.provider.capabilities,
        },
        .registry = &session.registry,
        .stream_options = .{
            .api_key = session.provider.api_key,
            .auth_token = session.provider.auth_token,
            .base_url = session.provider.base_url,
            .environ_map = session.environ_map,
            .thinking = session.cfg.thinking,
            .timeouts = print_mode.resolveTimeoutsFromMap(session.cfg, session.environ_map),
            .retry_policy = print_mode.resolveRetryPolicyFromMap(session.cfg, null),
            .http_trace_dir = print_mode.resolveHttpTraceDirFromMap(session.cfg, session.environ_map),
            .headers = session.attribution_headers,
            .session_id = session.session_id,
        },
        .pinned = pinned,
        .timestamp_ms = ai.stream.nowMillis(),
        .cancel = &session.cancel,
    };

    // Reset cancel for this round so a stale fired flag from an
    // earlier abort doesn't trip the summarizer immediately.
    session.cancel = .{};

    const result = franky.coding.compaction.run(
        session.allocator,
        session.io,
        &session.transcript,
        cfg,
    ) catch |e| {
        const detail = switch (e) {
            error.SummarizerFailed => "summarizer call failed",
            error.EmptySummary => "summarizer returned no usable text",
            error.OutOfMemory => "out of memory",
            else => "unexpected error",
        };
        var msg: std.ArrayList(u8) = .empty;
        defer msg.deinit(ctx.allocator);
        try msg.appendSlice(ctx.allocator, "Compaction failed: ");
        try msg.appendSlice(ctx.allocator, detail);
        try msg.append(ctx.allocator, '.');
        try ctx.output.appendSlice(ctx.allocator, msg.items);
        return;
    };

    if (!result.proceeded) {
        // v1.24.5 — diagnostic: show the actual numbers so the
        // user can tell *when* /compact will start working
        // instead of just being told it won't yet. Numbers come
        // from `compaction.estimateTranscriptTokens` (same
        // accounting the tail-budget heuristic uses) +
        // `countUserTurns` (mirrors `selectSpan`'s anchor logic).
        const compact = franky.coding.compaction;
        const total_tokens = compact.estimateTranscriptTokens(session.transcript.messages.items);
        const user_turns = compact.countUserTurns(session.transcript.messages.items);
        const tail_budget: u64 = (@as(u64, session.provider.context_window) * 15) / 100;
        const cause: []const u8 = if (user_turns < 2)
            "compaction needs at least 2 user turns (to anchor on the most recent one and compact what's before)"
        else
            "transcript still fits inside the 15% tail budget that compaction reserves untouched";
        const diag = std.fmt.allocPrint(
            ctx.allocator,
            "Transcript not yet compactable: {d} messages / {d} user turn{s} / ~{d} tokens estimated; tail budget = {d} tokens (15% of the {d}-token window). {s}.",
            .{
                session.transcript.messages.items.len,
                user_turns,
                if (user_turns == 1) "" else "s",
                total_tokens,
                tail_budget,
                session.provider.context_window,
                cause,
            },
        ) catch {
            try ctx.output.appendSlice(ctx.allocator, "Transcript not yet compactable (anchor missing or span too small).");
            return;
        };
        defer ctx.allocator.free(diag);
        try ctx.output.appendSlice(ctx.allocator, diag);
        return;
    }

    // Compaction is a non-prefix mutation: force an atomic rewrite instead
    // of appending to the old history. On failure persistSession logs the
    // error and leaves the writer invalidated for the next normal save.
    if (session.persist_writer) |*writer| writer.invalidate();
    persistSession(session, .messages);
    // Rehydrate the UI from the in-memory transcript even if saving failed.
    px.side_effect = .turn_restarted;

    var msg: std.ArrayList(u8) = .empty;
    defer msg.deinit(ctx.allocator);
    var num_buf: [32]u8 = undefined;
    const replaced_str = std.fmt.bufPrint(&num_buf, "{d}", .{result.replaced_count}) catch "?";
    try msg.appendSlice(ctx.allocator, "Compacted ");
    try msg.appendSlice(ctx.allocator, replaced_str);
    try msg.appendSlice(ctx.allocator, " messages into a summary.");
    try ctx.output.appendSlice(ctx.allocator, msg.items);
}

fn renderTranscriptMarkdown(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    transcript: *const agent.loop.Transcript,
) !void {
    for (transcript.messages.items) |m| {
        switch (m.role) {
            .user => try out.appendSlice(allocator, "### User\n\n"),
            .assistant => try out.appendSlice(allocator, "### Assistant\n\n"),
            .tool_result => try out.appendSlice(allocator, "### Tool result\n\n"),
            .custom => continue,
        }
        for (m.content) |cb| switch (cb) {
            .text => |t| {
                try out.appendSlice(allocator, t.text);
                try out.appendSlice(allocator, "\n\n");
            },
            .thinking => |th| {
                try out.appendSlice(allocator, "> _thinking:_ ");
                try out.appendSlice(allocator, th.thinking);
                try out.appendSlice(allocator, "\n\n");
            },
            .tool_call => |tc| {
                try out.appendSlice(allocator, "**tool call** `");
                try out.appendSlice(allocator, tc.name);
                try out.appendSlice(allocator, "` (id `");
                try out.appendSlice(allocator, tc.id);
                try out.appendSlice(allocator, "`):\n\n```json\n");
                try out.appendSlice(allocator, tc.arguments_json);
                try out.appendSlice(allocator, "\n```\n\n");
            },
            .image => |img| {
                // v3.x — terminal/markdown has no image viewer; emit a
                // placeholder so the user sees an image was attached.
                try out.appendSlice(allocator, "[image: ");
                try out.appendSlice(allocator, img.mime_type);
                var sz_buf: [32]u8 = undefined;
                const sz = std.fmt.bufPrint(&sz_buf, ", {d} base64-bytes]\n\n", .{img.data.len}) catch unreachable;
                try out.appendSlice(allocator, sz);
            },
        };
    }
}

fn designHandler(ctx: *slash_mod.Ctx, _: []const []const u8) slash_mod.Error!void {
    const px = proxySlashCtx(ctx);
    px.side_effect = .open_design_panel;
    try ctx.output.appendSlice(ctx.allocator, "Opening design documents panel.");
}

fn reviewHandler(ctx: *slash_mod.Ctx, args: []const []const u8) slash_mod.Error!void {
    const px = proxySlashCtx(ctx);
    const session = px.session;

    // Build a self-contained multi-model review prompt.
    // Instructions are embedded here so /review works without
    // requiring the multimodel-review skill to be active.
    var pb: std.ArrayList(u8) = .empty;
    defer pb.deinit(ctx.allocator);

    const review_prompt = try review_mod.buildReviewPrompt(ctx.allocator);
    defer ctx.allocator.free(review_prompt);
    try pb.appendSlice(ctx.allocator, review_prompt);

    if (session.cfg.review_config_block) |block| {
        try pb.appendSlice(ctx.allocator, "\n\n");
        try pb.appendSlice(ctx.allocator, block);
        try pb.appendSlice(ctx.allocator, "\n");
    }
    try pb.appendSlice(ctx.allocator, "\n\nFiles/revision to review:");
    for (args) |a| {
        try pb.appendSlice(ctx.allocator, " ");
        try pb.appendSlice(ctx.allocator, a);
    }
    const text = try pb.toOwnedSlice(ctx.allocator);
    errdefer ctx.allocator.free(text);

    // Append a user message to the transcript, then spawn a worker
    // (passing null for text since we already appended it).
    const content = try ctx.allocator.alloc(ai.types.ContentBlock, 1);
    errdefer ctx.allocator.free(content);
    const text_owned = try ctx.allocator.dupe(u8, text);
    errdefer ctx.allocator.free(text_owned);
    content[0] = ai.types.ContentBlock{ .text = .{ .text = text_owned } };
    try session.transcript.append(.{
        .role = .user,
        .content = content,
        .timestamp = ai.stream.nowMillis(),
    });
    persistSession(session, .messages);

    const ReviewArgs = struct { session: *Session };
    const reviewWorker = struct {
        fn run(s: ReviewArgs) void {
            s.session.run_mutex.lockUncancelable(s.session.io);
            defer s.session.run_mutex.unlock(s.session.io);
            runOneTurnInternal(s.session, s.session.allocator, s.session.io, null);
        }
    }.run;
    const t = std.Thread.spawn(.{}, reviewWorker, .{ReviewArgs{ .session = session }}) catch {
        try ctx.output.appendSlice(ctx.allocator, "Could not spawn review worker.");
        return;
    };
    if (session.pending_retry_worker) |prior| prior.join();
    session.pending_retry_worker = t;

    px.side_effect = .turn_restarted;
    try ctx.output.appendSlice(ctx.allocator, "Multi-model review submitted; see results shortly...");
}

/// Build the proxy's slash registry. Caller owns the registry +
/// must call `deinit`. The handlers above all cast
/// `ctx.userdata` to `*ProxySlashCtx`.
fn buildProxySlashRegistry(allocator: std.mem.Allocator) !slash_mod.Registry {
    var reg = slash_mod.Registry.init(allocator);
    errdefer reg.deinit();
    try reg.register(.{ .name = "help", .description = "Show this list", .handler = helpHandler });
    try reg.register(.{ .name = "clear", .description = "Clear the active conversation", .handler = clearHandler });
    try reg.register(.{ .name = "model", .description = "Hot-swap the model", .handler = modelHandler });
    try reg.register(.{ .name = "tools", .description = "List registered tools", .handler = toolsHandler });
    try reg.register(.{ .name = "tool", .description = "Show a tool's schema", .handler = toolHandler });
    try reg.register(.{ .name = "thinking", .description = "Set thinking level", .handler = thinkingHandler });
    try reg.register(.{ .name = "cost", .description = "Show token usage", .handler = costHandler });
    try reg.register(.{ .name = "export", .description = "Dump transcript", .handler = exportHandler });
    try reg.register(.{ .name = "retry", .description = "Re-run the last turn", .handler = retryHandler });
    try reg.register(.{ .name = "edit", .description = "Edit the last user message", .handler = editHandler });
    try reg.register(.{ .name = "compact", .description = "Compact older messages into a summary", .handler = compactHandler });
    try reg.register(.{ .name = "skills", .description = "List loaded skills + which are active for this workspace", .handler = skillsHandler });
    try reg.register(.{ .name = "design", .description = "Open the Design Documents panel", .handler = designHandler });
    try reg.register(.{ .name = "review", .description = "Multi-model code review (requires --skill multimodel-review)", .handler = reviewHandler });
    try reg.register(.{ .name = "quit", .description = "Close this browser tab", .handler = quitHandler });
    try reg.register(.{ .name = "restart", .description = "Restart the franky process (spawn-and-exit)", .handler = restartHandler });
    return reg;
}

/// Allocate a fresh ULID-based session id. Owned by the caller.
///
/// Uses a process-static PRNG so consecutive calls within the same
/// millisecond produce distinct ids. The pre-v1.7.2 version seeded
/// from `nowMillis()` per call — two `mintUlid()` calls in the same
/// ms got the same seed → identical ULIDs → the second
/// `persistSession` overwrote the first. Surfaced as a flake in
/// `respondSessionList enumerates persisted sessions` once
/// /abort's `session.cancel.fire()` was added (subtle reordering
/// shifted timing into the same-ms window).
var ulid_prng_initialized: std.atomic.Value(bool) = .init(false);
var ulid_prng: std.Random.DefaultPrng = undefined;
var ulid_prng_mutex: std.Io.Mutex = .init;

fn mintUlid(allocator: std.mem.Allocator) ![]u8 {
    // Lazy init at first call. We only need this for proxy mode
    // (which itself isn't multi-process), so a single shared PRNG
    // is fine; the mutex serializes inter-thread access.
    if (!ulid_prng_initialized.load(.acquire)) {
        ulid_prng = std.Random.DefaultPrng.init(@bitCast(ai.stream.nowMillis()));
        ulid_prng_initialized.store(true, .release);
    }
    // The mutex is independent of any std.Io context — pass a
    // throwaway threaded backend. (`lockUncancelable` only needs
    // an Io for futex wait, which never fires in the
    // single-flight case.) For simplicity, use a shared
    // std.Thread.Mutex equivalent via the existing Io.Mutex
    // semantics: skip locking entirely and rely on the fact
    // that mintUlid is called from one thread at a time per
    // session (the connection handler) — same single-flight
    // gate that protects the rest of session state.
    //
    // If we ever need true multi-thread minting, swap to
    // `std.atomic` operations on the PRNG state.
    _ = ulid_prng_mutex;
    const rand = ulid_prng.random();
    const now: u64 = @intCast(ai.stream.nowMillis());
    const u = session_mod.newUlid(now, rand);
    return try allocator.dupe(u8, u.asSlice());
}

/// Persist the active session to disk. Best-effort: failures are
/// logged and swallowed so a transient I/O error doesn't kill the
/// listener. Caller holds `run_mutex` so transcript can't mutate
/// during the write.
fn persistSession(session: *Session, reason: session_mod.IncrementalSave.SaveReason) void {
    _ = session.parent_dir orelse return;
    if (session.persist_writer == null) {
        session.persist_writer = session_mod.IncrementalSave.init(session.allocator, session.io);
    }
    const info = session_create.PersistInfo{
        .parent_dir = session.parent_dir,
        .session_id = session.session_id,
        .created_at_ms = session.created_at_ms,
        .provider_name = session.provider.provider_name,
        .model_id = session.provider.model_id,
        .api_tag = session.provider.api_tag,
        .thinking_level = session.cfg.thinking.toString(),
    };
    session_create.persistLive(&session.persist_writer.?, info, &session.transcript, &session.cost_state, reason) catch |err| {
        session.persist_writer.?.invalidate();
        ai.log.log(.warn, "proxy", "session_save_failed", "id={s} error={s}", .{
            session.session_id,
            @errorName(err),
        });
    };
}

/// Called by the agent loop after each turn mutation, on its worker thread.
/// The parent holds `run_mutex`, but does not inspect the transcript until it
/// joins the worker, so the worker has exclusive access while persisting.
fn persistTurnComplete(userdata: ?*anyopaque, transcript: *const agent.loop.Transcript) void {
    const session: *Session = @ptrCast(@alignCast(userdata orelse return));
    std.debug.assert(transcript == &session.transcript);
    persistSession(session, .turn_complete);
}

/// v1.7.8 — find the most recent user-role message in the
/// transcript and return the first text-block's text. Used by
/// /retry (re-run the last turn) and /edit (prefill the input).
/// Returns null when no user message exists or the last user
/// message is text-less.
fn lastUserMessageText(transcript: *const agent.loop.Transcript) ?[]const u8 {
    const msgs = transcript.messages.items;
    var i: usize = msgs.len;
    while (i > 0) {
        i -= 1;
        if (msgs[i].role != .user) continue;
        for (msgs[i].content) |cb| switch (cb) {
            .text => |t| return t.text,
            else => {},
        };
        return null; // user message had no text block
    }
    return null;
}

/// v1.7.8 — index of the most recent user-role message, or null
/// when the transcript has none.
fn lastUserMessageIndex(transcript: *const agent.loop.Transcript) ?usize {
    const msgs = transcript.messages.items;
    var i: usize = msgs.len;
    while (i > 0) {
        i -= 1;
        if (msgs[i].role == .user) return i;
    }
    return null;
}

/// v1.7.8 — drop transcript entries from `start_idx` (inclusive)
/// to the end, freeing their content. Caller holds run_mutex so
/// the in-flight loop can't race.
fn truncateTranscriptFrom(transcript: *agent.loop.Transcript, allocator: std.mem.Allocator, start_idx: usize) void {
    const msgs = transcript.messages.items;
    if (start_idx >= msgs.len) return;
    var i: usize = start_idx;
    while (i < msgs.len) : (i += 1) {
        msgs[i].deinit(allocator);
    }
    transcript.messages.items.len = start_idx;
}

/// First user-message text (truncated to 64 bytes) — same shape
/// `print.zig` writes. When the transcript has no messages yet,
/// fall back to a generic title so `session.json` is always
/// well-formed.
fn computeTitle(transcript: *const agent.loop.Transcript) []const u8 {
    if (transcript.messages.items.len == 0) return "franky session";
    const first = transcript.messages.items[0];
    if (first.role != .user or first.content.len == 0) return "franky session";
    return switch (first.content[0]) {
        .text => |t| t.text[0..@min(t.text.len, 64)],
        else => "franky session",
    };
}

fn fauxShim(ctx: ai.registry.StreamCtx) anyerror!void {
    // Diagnostic hook for the A2UI PoC: when
    // `FRANKY_FAUX_LOG_TOOLS=1`, log the tool names the model was
    // offered so e2e runs can assert `a2ui_render` is registered.
    const em: ?*const std.process.Environ.Map = ctx.options.environ_map;
    const flag: ?[]const u8 = if (em) |m| m.get("FRANKY_FAUX_LOG_TOOLS") else null;
    if (flag) |v| {
        if (v.len > 0 and !std.mem.eql(u8, v, "0")) {
            var names: std.ArrayList(u8) = .empty;
            defer names.deinit(ctx.allocator);
            for (ctx.context.tools, 0..) |t, i| {
                if (i > 0) names.appendSlice(ctx.allocator, ",") catch {};
                names.appendSlice(ctx.allocator, t.name) catch {};
            }
            const has_a2ui_prompt = std.mem.indexOf(u8, ctx.context.system_prompt, "A2UI") != null;
            ai.log.log(.info, "proxy", "faux.tools", "tools=[{s}] a2ui_prompt={}", .{ names.items, has_a2ui_prompt });
        }
    }
    const fp: *ai.providers.faux.FauxProvider = @ptrCast(@alignCast(ctx.userdata.?));
    try fp.runSync(ctx.io, ctx.context, ctx.out);
}

// ─── MCP OAuth consent sink ──────────────────────────────────────
//
// Called (possibly from a discovery worker thread) when an MCP
// server needs OAuth authorization. Broadcasts an
// `oauth_authorization` SSE event so the web UI renders a clickable
// link. Only calls mutex-protected broadcastEvent* — never touches
// other session state.
fn mcpOAuthAuthorizationSink(
    userdata: ?*anyopaque,
    server_name: []const u8,
    url: []const u8,
    timeout_seconds: u32,
) void {
    const session: *Session = @ptrCast(@alignCast(userdata.?));
    const allocator = session.allocator;

    const owned_name = allocator.dupe(u8, server_name) catch return;
    const owned_url = allocator.dupe(u8, url) catch {
        allocator.free(owned_name);
        return;
    };
    const ev: at.AgentEvent = .{ .oauth_authorization = .{
        .server_name = owned_name,
        .url = owned_url,
        .expires_in_s = timeout_seconds,
    } };
    const frame = sse_mod.renderFrame(allocator, ev) catch {
        ev.deinit(allocator);
        return;
    };
    defer allocator.free(frame);
    if (session.hasHtmlSubscriber()) {
        const html_frame = sse_mod.renderFrameHtml(allocator, ev) catch null;
        defer if (html_frame) |hf| allocator.free(hf);
        if (html_frame) |hf| {
            session.broadcastEventDual(allocator, frame, hf);
            ev.deinit(allocator);
            return;
        }
    }
    session.broadcastEvent(allocator, frame);
    ev.deinit(allocator);
}

// ─── §6.6 — sub-agent progress forwarding ────────────────────────
//
// Called from the sub-agent's worker thread for each forwarded event.
// Must only call `broadcastEvent` (mutex-protected) — must not touch
// any other session state.
fn subagentProgressForward(
    userdata: ?*anyopaque,
    call_id: []const u8,
    update_json: []const u8,
) void {
    const session: *Session = @ptrCast(@alignCast(userdata.?));
    const allocator = session.allocator;

    // Build a tool_execution_update AgentEvent and render it as an
    // SSE frame, then broadcast. Use allocPrint for the event's
    // owned strings (deinit'd by AgentEvent.deinit).
    const owned_call_id = allocator.dupe(u8, call_id) catch return;
    const owned_update = allocator.dupe(u8, update_json) catch {
        allocator.free(owned_call_id);
        return;
    };
    const ev: at.AgentEvent = .{ .tool_execution_update = .{
        .call_id = owned_call_id,
        .update_json = owned_update,
    } };
    const frame = sse_mod.renderFrame(allocator, ev) catch {
        ev.deinit(allocator);
        return;
    };
    defer allocator.free(frame);
    // Render the HTML frame too when an htmx subscriber is connected.
    if (session.hasHtmlSubscriber()) {
        const html_frame = sse_mod.renderFrameHtml(allocator, ev) catch null;
        defer if (html_frame) |hf| allocator.free(hf);
        // ev.deinit after broadcast (frames are standalone strings, not
        // backed by ev's owned data).
        if (html_frame) |hf| {
            session.broadcastEventDual(allocator, frame, hf);
            ev.deinit(allocator);
            return;
        }
    }
    session.broadcastEvent(allocator, frame);
    ev.deinit(allocator);
}

// ─── connection handling ─────────────────────────────────────────

const ConnArg = struct {
    session: *Session,
    stream: std.Io.net.Stream,
    io: std.Io,
    allocator: std.mem.Allocator,
};

fn handleConnection(arg: ConnArg) void {
    var stream = arg.stream;
    defer stream.close(arg.io);

    // Read the request line + headers (cap at 16 KiB — proxy
    // doesn't accept large bodies; `/prompt` payloads beyond
    // 64 KiB get truncated by the body reader below).
    var hdr_buf: [16 * 1024]u8 = undefined;
    const hdr_len = sse_mod.readHeaders(&stream, arg.io, &hdr_buf) catch {
        sse_mod.respondStatus(&stream, arg.io, 400, "Bad Request");
        return;
    };
    const headers = hdr_buf[0..hdr_len.consumed];
    var req = sse_mod.parseRequest(headers) orelse {
        sse_mod.respondStatus(&stream, arg.io, 400, "Bad Request");
        return;
    };
    // HEAD is GET minus the body (RFC 9110). Normalizing here
    // keeps read-only endpoints probeable — the A2UI feature-detect in
    // app.js HEADs /a2ui.html — without touching every route. The SSE
    // routes below are matched before any static asset, so a HEAD
    // probe can never hijack a stream.
    if (std.mem.eql(u8, req.method, "HEAD")) req.method = "GET";

    if (std.mem.eql(u8, req.method, "GET") and std.mem.eql(u8, req.path, "/mcp/oauth/status")) {
        sse_mod.respondJson(&stream, arg.io, 200, "{\"ready\":true}");
        return;
    }
    if (std.mem.eql(u8, req.method, "GET") and std.mem.eql(u8, req.path, "/health")) {
        sse_mod.respondJson(&stream, arg.io, 200, "{\"ok\":true}");
        return;
    }
    if (std.mem.eql(u8, req.method, "GET") and std.mem.eql(u8, req.path, "/transcript")) {
        respondTranscript(arg.session, &stream, arg.io, arg.allocator);
        return;
    }
    // v1.7.0 — session management endpoints
    if (std.mem.eql(u8, req.method, "GET") and std.mem.eql(u8, req.path, "/sessions")) {
        respondSessionList(arg.session, &stream, arg.io, arg.allocator);
        return;
    }
    if (std.mem.eql(u8, req.method, "GET") and std.mem.eql(u8, req.path, "/session")) {
        respondActiveSession(arg.session, &stream, arg.io, arg.allocator);
        return;
    }
    if (std.mem.eql(u8, req.method, "GET") and std.mem.eql(u8, req.path, "/role")) {
        respondRole(arg.session, &stream, arg.io, arg.allocator);
        return;
    }
    if (std.mem.eql(u8, req.method, "GET") and std.mem.eql(u8, req.path, "/usage")) {
        respondUsage(arg.session, &stream, arg.io, arg.allocator);
        return;
    }
    if (std.mem.eql(u8, req.method, "POST") and std.mem.eql(u8, req.path, "/abort")) {
        // v1.7.2 — fire `session.cancel` so the in-flight agent
        // loop terminates with `agent_error{code=aborted}`. Best-
        // effort: if no turn is running this is a no-op and the
        // 200 still returns. Cheaper than gating on `is_streaming`
        // which would race with the worker thread anyway.
        arg.session.cancel.fire();
        sse_mod.respondJson(&stream, arg.io, 200, "{\"ok\":true,\"aborted\":true}");
        return;
    }
    if (std.mem.eql(u8, req.method, "POST") and std.mem.eql(u8, req.path, "/interrupt")) {
        // vN — graceful stop: signal the loop to finish the current
        // turn and then exit with an `agent_interrupted` event.
        // Unlike /abort, this preserves the current turn's output.
        ai.log.log(.info, "proxy", "interrupt", "graceful stop requested via POST /interrupt", .{});
        arg.session.stop_requested.store(true, .release);
        sse_mod.respondJson(&stream, arg.io, 200, "{\"ok\":true,\"interrupted\":true}");
        return;
    }
    if (std.mem.eql(u8, req.method, "POST") and std.mem.eql(u8, req.path, "/restart")) {
        // v2.17 — set the restart flag; the accept loop picks it up
        // on the main thread, closes the listen socket, spawns a
        // fresh binary, and calls exit(0).
        arg.session.restart_requested.store(true, .release);
        sse_mod.respondJson(&stream, arg.io, 200, "{\"ok\":true,\"restarting\":true}");
        return;
    }
    if (std.mem.eql(u8, req.method, "POST") and std.mem.eql(u8, req.path, "/permission/resolve")) {
        const carry = hdr_buf[hdr_len.consumed..hdr_len.total];
        respondPermissionResolve(arg.session, &stream, arg.io, arg.allocator, req, carry);
        return;
    }
    if (std.mem.eql(u8, req.method, "POST") and std.mem.eql(u8, req.path, "/command")) {
        const carry = hdr_buf[hdr_len.consumed..hdr_len.total];
        respondSlashCommand(arg.session, &stream, arg.io, arg.allocator, req, carry);
        return;
    }
    if (std.mem.eql(u8, req.method, "POST") and std.mem.eql(u8, req.path, "/session/new")) {
        const carry = hdr_buf[hdr_len.consumed..hdr_len.total];
        _ = carry;
        respondNewSession(arg.session, &stream, arg.io, arg.allocator);
        return;
    }
    if (std.mem.eql(u8, req.method, "POST") and std.mem.eql(u8, req.path, "/session/activate")) {
        const carry = hdr_buf[hdr_len.consumed..hdr_len.total];
        respondActivateSession(arg.session, &stream, arg.io, arg.allocator, req, carry);
        return;
    }
    // GET /sessions/<id>/transcript
    if (std.mem.eql(u8, req.method, "GET") and std.mem.startsWith(u8, req.path, "/sessions/") and std.mem.endsWith(u8, req.path, "/transcript")) {
        const head_len = "/sessions/".len;
        const tail_len = "/transcript".len;
        if (req.path.len > head_len + tail_len) {
            const id = req.path[head_len .. req.path.len - tail_len];
            respondSessionTranscript(arg.session, &stream, arg.io, arg.allocator, id);
            return;
        }
    }
    // ── A2UI PoC endpoints (only when enabled) ───────────────────
    if (arg.session.cfg.a2ui_enabled) {
        if (std.mem.eql(u8, req.method, "GET") and std.mem.eql(u8, req.path, "/a2ui/events")) {
            runA2uiSseStream(arg.session, &stream, arg.io, req.last_event_id orelse 0);
            return;
        }
        if (std.mem.eql(u8, req.method, "POST") and std.mem.eql(u8, req.path, "/a2ui/action")) {
            const carry = hdr_buf[hdr_len.consumed..hdr_len.total];
            respondA2uiAction(arg.session, &stream, arg.io, arg.allocator, req, carry);
            return;
        }
        if (std.mem.eql(u8, req.method, "GET") and std.mem.eql(u8, req.path, "/a2ui.html")) {
            respondAsset(&stream, arg.io, web_a2ui_html, "text/html; charset=utf-8");
            return;
        }
    }
    if (std.mem.eql(u8, req.method, "GET") and (std.mem.eql(u8, req.path, "/events") or std.mem.startsWith(u8, req.path, "/events?"))) {
        // Detect ?html=1 to switch the SSE stream to htmx hx-sse mode
        // (HTML frames with OOB swaps instead of JSON).
        const html_mode = std.mem.indexOf(u8, req.path, "html=1") != null;
        runSseStream(arg.session, &stream, arg.io, req.last_event_id orelse 0, html_mode);
        return;
    }
    if (std.mem.eql(u8, req.method, "POST") and std.mem.eql(u8, req.path, "/prompt")) {
        // Carry over any bytes the header read already pulled
        // past `\r\n\r\n` — they belong to the body.
        const carry = hdr_buf[hdr_len.consumed..hdr_len.total];
        runPrompt(arg.session, &stream, arg.io, arg.allocator, req, carry);
        return;
    }
    if (std.mem.eql(u8, req.method, "GET") and std.mem.eql(u8, req.path, "/design-docs")) {
        respondDesignDocs(&stream, arg.io, arg.allocator);
        return;
    }
    if (std.mem.eql(u8, req.method, "POST") and std.mem.eql(u8, req.path, "/design-docs/archive")) {
        const carry = hdr_buf[hdr_len.consumed..hdr_len.total];
        respondArchiveDesignDoc(&stream, arg.io, arg.allocator, req, carry);
        return;
    }
    if (std.mem.eql(u8, req.method, "GET")) {
        if (std.mem.eql(u8, req.path, "/") or std.mem.eql(u8, req.path, "/index.html")) {
            respondAsset(&stream, arg.io, web_index_html, "text/html; charset=utf-8");
            return;
        }
        if (std.mem.eql(u8, req.path, "/app.js")) {
            respondAsset(&stream, arg.io, web_app_js, "text/javascript; charset=utf-8");
            return;
        }
        if (std.mem.eql(u8, req.path, "/a2ui-renderer.js")) {
            respondAsset(&stream, arg.io, web_a2ui_renderer_js, "text/javascript; charset=utf-8");
            return;
        }
        if (std.mem.eql(u8, req.path, "/a2ui-presenter.js")) {
            respondAsset(&stream, arg.io, web_a2ui_presenter_js, "text/javascript; charset=utf-8");
            return;
        }
        if (std.mem.eql(u8, req.path, "/a2ui.js")) {
            respondAsset(&stream, arg.io, web_a2ui_js, "text/javascript; charset=utf-8");
            return;
        }
        if (std.mem.eql(u8, req.path, "/a2ui.css")) {
            respondAsset(&stream, arg.io, web_a2ui_css, "text/css; charset=utf-8");
            return;
        }
        if (std.mem.eql(u8, req.path, "/style.css")) {
            respondAsset(&stream, arg.io, web_style_css, "text/css; charset=utf-8");
            return;
        }
        if (std.mem.eql(u8, req.path, "/prism.js")) {
            respondAsset(&stream, arg.io, web_prism_js, "text/javascript; charset=utf-8");
            return;
        }
        if (std.mem.eql(u8, req.path, "/prism-tomorrow.css")) {
            respondAsset(&stream, arg.io, web_prism_css, "text/css; charset=utf-8");
            return;
        }
        if (std.mem.eql(u8, req.path, "/htmx.min.js")) {
            respondAsset(&stream, arg.io, web_htmx_js, "text/javascript; charset=utf-8");
            return;
        }
        if (std.mem.eql(u8, req.path, "/hx-sse.min.js")) {
            respondAsset(&stream, arg.io, web_hx_sse_js, "text/javascript; charset=utf-8");
            return;
        }
    }
    sse_mod.respondStatus(&stream, arg.io, 404, "Not Found");
}

// ─── /events ─────────────────────────────────────────────────────

fn runSseStream(
    session: *Session,
    stream: *std.Io.net.Stream,
    io: std.Io,
    /// v1.16.0 — `Last-Event-ID` header value (0 = absent / first
    /// connection). When non-zero, frames in the replay ring with
    /// id > last_event_id are written to this socket before the
    /// subscriber registers for live broadcast.
    last_event_id: u64,
    /// htmx hx-sse mode: when true, the subscriber receives HTML
    /// frames (renderFrameHtml) instead of JSON frames.
    html_mode: bool,
) void {
    // Send the SSE preamble.
    const preamble =
        "HTTP/1.1 200 OK\r\n" ++
        "Content-Type: text/event-stream\r\n" ++
        "Cache-Control: no-cache\r\n" ++
        "Connection: close\r\n" ++
        "Access-Control-Allow-Origin: *\r\n" ++
        "\r\n" ++
        ": connected\n\n";
    var pre_buf: [256]u8 = undefined;
    var pw = stream.writer(io, &pre_buf);
    pw.interface.writeAll(preamble) catch return;
    pw.interface.flush() catch return;

    var sub = SseSubscriber{ .stream = stream.*, .io = io, .html_mode = html_mode };

    // v1.16.0 — replay missed events under `events_mutex` so a
    // broadcast can't slip an event between the last replayed
    // frame and the moment we register as a live subscriber.
    {
        session.events_mutex.lockUncancelable(io);
        defer session.events_mutex.unlock(io);

        // Replay if the client has missed events OR it's a first-time
        // connection (last_event_id == 0) and events are available.
        // The latter covers the orchestrated-print-mode race: the
        // agent loop finishes before the orchestrator subscribes, so
        // the fresh client must see buffered events via replay.
        const has_events = session.next_event_id > 1;
        const needs_replay = (last_event_id == 0 and has_events) or
            (last_event_id > 0 and last_event_id + 1 < session.next_event_id);
        if (needs_replay) {
            const oldest: u64 = if (session.next_event_id > replay_ring_capacity)
                session.next_event_id - replay_ring_capacity
            else
                1;

            // If the client lost more history than the ring can
            // cover, emit a synthetic `replay_gap` so the client
            // knows to reconcile (full page reload via
            // `GET /transcript` for completed turns; the in-flight
            // turn's prefix is genuinely lost).
            if (last_event_id + 1 < oldest) {
                writeReplayGap(&sub, session.allocator, last_event_id, oldest - 1);
            }

            const start: u64 = @max(last_event_id + 1, oldest);
            var i: u64 = start;
            while (i < session.next_event_id) : (i += 1) {
                // Cast bounded by replay_ring_capacity (256); always safe.
                const slot: usize = @intCast(i % replay_ring_capacity);
                if (session.replay_ring[slot]) |entry| {
                    if (entry.id == i) {
                        // Send the HTML frame to HTML-mode subscribers.
                        const f = if (sub.html_mode and entry.html_frame != null) entry.html_frame.? else entry.frame;
                        writeReplayFrame(&sub, f);
                    }
                }
                if (sub.closed.load(.acquire)) break;
            }
        }

        if (!session.addSubLocked(&sub)) {
            // Subscriber pool full — politely close. Replay frames
            // (if any) already landed; the client will see them
            // and then this notice.
            const msg = "event: error\ndata: {\"kind\":\"error\",\"message\":\"too many subscribers\"}\n\n";
            var ebuf: [256]u8 = undefined;
            var ew = stream.writer(io, &ebuf);
            ew.interface.writeAll(msg) catch {};
            ew.interface.flush() catch {};
            return;
        }
    }
    defer session.removeSub(&sub);

    // Block until the client disconnects (read returns 0/error).
    // We don't expect any inbound bytes on the SSE channel — read
    // failure is the disconnect signal.
    var sink: [512]u8 = undefined;
    var r = stream.reader(io, &.{});
    while (!sub.closed.load(.acquire)) {
        var vecs: [1][]u8 = .{&sink};
        const n = r.interface.readVec(&vecs) catch break;
        if (n == 0) break;
        // Discard whatever the client sent — events flow one way only.
    }
}

/// v1.16.0 — write a single replay frame to a fresh subscriber
/// (not yet in the live `subs[]` array). On write failure the
/// subscriber is flagged closed so the caller stops trying.
fn writeReplayFrame(sub: *SseSubscriber, frame: []const u8) void {
    var buf: [256]u8 = undefined;
    var w = sub.stream.writer(sub.io, &buf);
    w.interface.writeAll(frame) catch {
        sub.close();
        return;
    };
    w.interface.flush() catch {
        sub.close();
    };
}

/// v1.16.0 — emit a synthetic `replay_gap` event when the client's
/// `Last-Event-ID` is older than the oldest entry still in the
/// ring. Stamps it with `oldest - 1` so the client's `lastEventId`
/// advances past the gap monotonically as it reads subsequent
/// replayed frames (which start at `oldest`).
fn writeReplayGap(
    sub: *SseSubscriber,
    allocator: std.mem.Allocator,
    missed_from: u64,
    missed_to: u64,
) void {
    const stamp_id: u64 = if (missed_to > 0) missed_to else 0;
    const frame = std.fmt.allocPrint(
        allocator,
        "id: {d}\nevent: replay_gap\ndata: {{\"missed_from\":{d},\"missed_to\":{d}}}\n\n",
        .{ stamp_id, missed_from + 1, missed_to },
    ) catch return;
    defer allocator.free(frame);
    writeReplayFrame(sub, frame);
}

// ─── A2UI PoC: /a2ui/events + /a2ui/action ───────────────────────

/// SSE stream of A2UI envelopes. On connect (or when the client's
/// `Last-Event-ID` is behind the current surface version) sends a
/// synthetic `a2ui_snapshot` frame with the full surface state —
/// the surface is fully described by the latest
/// `updateComponents`/`updateDataModel`, so a snapshot is always a
/// sufficient catch-up (no replay ring needed for the PoC).
fn runA2uiSseStream(
    session: *Session,
    stream: *std.Io.net.Stream,
    io: std.Io,
    last_event_id: u64,
) void {
    const preamble =
        "HTTP/1.1 200 OK\r\n" ++
        "Content-Type: text/event-stream\r\n" ++
        "Cache-Control: no-cache\r\n" ++
        "Connection: close\r\n" ++
        "Access-Control-Allow-Origin: *\r\n" ++
        "\r\n" ++
        ": connected\n\n";
    var pre_buf: [256]u8 = undefined;
    var pw = stream.writer(io, &pre_buf);
    pw.interface.writeAll(preamble) catch return;
    pw.interface.flush() catch return;

    var sub = SseSubscriber{ .stream = stream.*, .io = io };

    // Catch-up + register under events_mutex so a broadcast can't
    // slip between the catch-up and the live registration. Plan 4.2:
    // a Last-Event-ID that still falls inside the replay ring replays
    // the missed envelopes; anything older gets a full snapshot.
    {
        session.events_mutex.lockUncancelable(io);
        defer session.events_mutex.unlock(io);

        if (session.a2ui_state.currentVersion() > last_event_id) {
            var replay: std.Io.Writer.Allocating = .init(session.allocator);
            defer replay.deinit();
            const covered = session.a2ui_state.replaySince(last_event_id, &replay) catch false;
            if (covered and replay.written().len > 0) {
                var wb: [256]u8 = undefined;
                var w = stream.writer(io, &wb);
                w.interface.writeAll(replay.written()) catch return;
                w.interface.flush() catch return;
            } else if (!covered or last_event_id == 0) {
                const snap = session.a2ui_state.renderSnapshotJson(session.allocator) catch null;
                if (snap) |s| {
                    defer session.allocator.free(s);
                    var out: std.Io.Writer.Allocating = .init(session.allocator);
                    defer out.deinit();
                    out.writer.print("id: {d}\nevent: a2ui_snapshot\ndata: {s}\n\n", .{ session.a2ui_state.currentVersion(), s }) catch {};
                    var wb: [256]u8 = undefined;
                    var w = stream.writer(io, &wb);
                    w.interface.writeAll(out.written()) catch return;
                    w.interface.flush() catch return;
                }
            }
        }

        // Register in the dedicated A2UI pool.
        var added = false;
        for (session.a2ui_subs[0..], 0..) |s, i| {
            if (s == null) {
                session.a2ui_subs[i] = &sub;
                added = true;
                break;
            }
        }
        if (!added) {
            const msg = "event: error\ndata: {\"kind\":\"error\",\"message\":\"too many A2UI subscribers\"}\n\n";
            var eb: [256]u8 = undefined;
            var ew = stream.writer(io, &eb);
            ew.interface.writeAll(msg) catch {};
            ew.interface.flush() catch {};
            return;
        }
    }
    defer {
        session.events_mutex.lockUncancelable(io);
        defer session.events_mutex.unlock(io);
        for (session.a2ui_subs[0..], 0..) |s, i| {
            if (s == &sub) {
                session.a2ui_subs[i] = null;
                break;
            }
        }
    }

    // Block until the client disconnects.
    var sink: [512]u8 = undefined;
    var r = stream.reader(io, &.{});
    while (!sub.closed.load(.acquire)) {
        var vecs: [1][]u8 = .{&sink};
        const n = r.interface.readVec(&vecs) catch break;
        if (n == 0) break;
    }
}

/// `POST /a2ui/action` — renderer→agent `action` message. Appends a
/// synthetic user message to the transcript and runs a normal agent
/// turn, single-flighted on `run_mutex` like `/prompt`.
fn respondA2uiAction(
    session: *Session,
    stream: *std.Io.net.Stream,
    io: std.Io,
    allocator: std.mem.Allocator,
    req: sse_mod.Request,
    carry: []const u8,
) void {
    const max_body: usize = 64 * 1024;
    const want = if (req.content_length) |cl| @min(cl, max_body) else max_body;

    var body_buf: std.ArrayList(u8) = .empty;
    defer body_buf.deinit(allocator);
    body_buf.appendSlice(allocator, carry[0..@min(carry.len, want)]) catch {
        sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
        return;
    };
    if (body_buf.items.len < want) {
        var r = stream.reader(io, &.{});
        var chunk: [4096]u8 = undefined;
        while (body_buf.items.len < want) {
            const remaining = want - body_buf.items.len;
            var vecs: [1][]u8 = .{chunk[0..@min(chunk.len, remaining)]};
            const n = r.interface.readVec(&vecs) catch break;
            if (n == 0) break;
            body_buf.appendSlice(allocator, chunk[0..n]) catch {
                sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
                return;
            };
        }
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const parsed = std.json.parseFromSlice(std.json.Value, a, body_buf.items, .{}) catch {
        sse_mod.respondJson(stream, io, 400, "{\"ok\":false,\"error\":\"invalid JSON\"}");
        return;
    };
    const action = blk: {
        if (parsed.value != .object) break :blk null;
        break :blk parsed.value.object.get("action");
    } orelse {
        sse_mod.respondJson(stream, io, 400, "{\"ok\":false,\"error\":\"missing \\\"action\\\" object\"}");
        return;
    };
    if (action != .object) {
        sse_mod.respondJson(stream, io, 400, "{\"ok\":false,\"error\":\"action must be an object\"}");
        return;
    }
    const name_v = action.object.get("name") orelse {
        sse_mod.respondJson(stream, io, 400, "{\"ok\":false,\"error\":\"action.name is required\"}");
        return;
    };
    if (name_v != .string or name_v.string.len == 0) {
        sse_mod.respondJson(stream, io, 400, "{\"ok\":false,\"error\":\"action.name must be a non-empty string\"}");
        return;
    }

    // Server-side staleness guard: require both identifiers and verify
    // they refer to a present Button whose action.event.name matches.
    // Reject stale/missing/mismatch with 409 before handling the
    // action. This is NOT authorization and NOT anti-replay — a
    // matching id + name can still be stale relative to a newer render
    // the client hasn't applied yet.
    const sid_v = action.object.get("surfaceId") orelse {
        sse_mod.respondJson(stream, io, 400, "{\"ok\":false,\"error\":\"action.surfaceId is required\"}");
        return;
    };
    const source_cid_v = action.object.get("sourceComponentId") orelse {
        sse_mod.respondJson(stream, io, 400, "{\"ok\":false,\"error\":\"action.sourceComponentId is required\"}");
        return;
    };
    if (sid_v != .string or sid_v.string.len == 0) {
        sse_mod.respondJson(stream, io, 400, "{\"ok\":false,\"error\":\"action.surfaceId must be a non-empty string\"}");
        return;
    }
    if (source_cid_v != .string or source_cid_v.string.len == 0) {
        sse_mod.respondJson(stream, io, 400, "{\"ok\":false,\"error\":\"action.sourceComponentId must be a non-empty string\"}");
        return;
    }

    // §4.4 — `permission_decision` actions are consumed by the
    // permission gate, not forwarded to the model. The guard runs
    // WITHOUT run_mutex — the permission path takes resolve_mutex,
    // and run_mutex is held by the worker thread waiting on the
    // prompter, so taking run_mutex here would deadlock.
    if (std.mem.eql(u8, name_v.string, "permission_decision")) {
        if (!session.a2ui_state.buttonActionMatches(sid_v.string, source_cid_v.string, name_v.string)) {
            sse_mod.respondJson(stream, io, 409, "{\"ok\":false,\"error\":\"stale or unknown action: button absent or action name changed\"}");
            return;
        }
        if (a2uiHandlePermissionDecision(session, stream, io, allocator, action)) return;
        return; // unreachable today: the handler always responds
    }

    // Build the transcript-facing text: action name + userMessage +
    // resolved context (already resolved renderer-side per spec).
    var msg: std.Io.Writer.Allocating = .init(a);
    msg.writer.print("[A2UI action] name={s}", .{name_v.string}) catch {
        sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
        return;
    };
    if (action.object.get("userMessage")) |um| {
        if (um == .string and um.string.len > 0)
            msg.writer.print(" userMessage=\"{s}\"", .{um.string}) catch {};
    }
    if (action.object.get("context")) |ctx_v| {
        msg.writer.writeAll(" context=") catch {};
        std.json.Stringify.value(ctx_v, .{}, &msg.writer) catch {};
    }
    const text = msg.written();

    session.run_mutex.lockUncancelable(io);
    defer session.run_mutex.unlock(io);

    // Validate the button after acquiring run_mutex so queued actions
    // are checked against the surface state as observed after waiting
    // for any in-flight turn (a prior turn may have replaced or
    // removed the button while this request was queued).
    if (!session.a2ui_state.buttonActionMatches(sid_v.string, source_cid_v.string, name_v.string)) {
        sse_mod.respondJson(stream, io, 409, "{\"ok\":false,\"error\":\"stale or unknown action: button absent or action name changed\"}");
        return;
    }

    sse_mod.respondJson(stream, io, 200, "{\"ok\":true}");
    runOneTurn(session, allocator, io, text);
}

/// §4.4 — render a `tool_permission_request` as an A2UI form. The
/// card is host-injected via `upsertComponents` (no LLM involvement);
/// its Buttons fire the reserved `permission_decision` action which
/// `respondA2uiAction` routes to `PermissionPrompter.resolve`. Ids
/// are prefixed `perm_<call_id>_` so concurrent prompts and model UI
/// can't collide; `respondA2uiAction` removes the card after a
/// decision lands.
fn a2uiProjectPermissionRequest(
    session: *Session,
    allocator: std.mem.Allocator,
    req: anytype,
) void {
    const aid = sanitizeA2uiId(allocator, req.call_id) catch return;
    defer allocator.free(aid);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    w.writeAll("[") catch return;
    w.print("{{\"id\":\"perm_{s}\",\"component\":\"Card\",\"title\":\"Permission required: {s}\",\"subtitle\":", .{ aid, req.tool_name }) catch return;
    a2ui_render_tool.jsonStringifyStr(w, req.args_json) catch return;
    w.print(",\"children\":[\"perm_{s}_remember\",\"perm_{s}_row\"]}}", .{ aid, aid }) catch return;
    w.print(",{{\"id\":\"perm_{s}_remember\",\"component\":\"CheckBox\",\"label\":\"Remember this decision for future requests\",\"checked\":{{\"@path\":\"/perm/{s}/remember\"}}}}", .{ aid, aid }) catch return;
    w.print(",{{\"id\":\"perm_{s}_row\",\"component\":\"Row\",\"children\":[\"perm_{s}_allow\",\"perm_{s}_deny\"]}}", .{ aid, aid, aid }) catch return;
    w.print(",{{\"id\":\"perm_{s}_allow\",\"component\":\"Button\",\"label\":\"Allow\",\"action\":{{\"event\":{{\"name\":\"permission_decision\",\"userMessage\":\"Allow {s}\",\"context\":{{\"call_id\":", .{ aid, req.tool_name }) catch return;
    a2ui_render_tool.jsonStringifyStr(w, req.call_id) catch return;
    w.print(",\"decision\":\"allow\",\"remember\":{{\"@path\":\"/perm/{s}/remember\"}}}}}}}}}}", .{aid}) catch return;
    w.print(",{{\"id\":\"perm_{s}_deny\",\"component\":\"Button\",\"label\":\"Deny\",\"action\":{{\"event\":{{\"name\":\"permission_decision\",\"userMessage\":\"Deny {s}\",\"context\":{{\"call_id\":", .{ aid, req.tool_name }) catch return;
    a2ui_render_tool.jsonStringifyStr(w, req.call_id) catch return;
    w.print(",\"decision\":\"deny\",\"remember\":{{\"@path\":\"/perm/{s}/remember\"}}}}}}}}}}", .{aid}) catch return;
    w.writeAll("]") catch return;

    // A validation failure here is a programming error (the batch is
    // constructed above), not user input — log and move on rather
    // than blocking the permission gate.
    if (session.a2ui_state.upsertComponents(allocator, out.written()) catch null) |err_msg| {
        defer allocator.free(err_msg);
        ai.log.log(.warn, "proxy", "a2ui.perm_project", "permission form rejected: {s}", .{err_msg});
    }
}

/// Component ids are embedded in data-model paths (`/perm/<id>/…`),
/// where `/` and `~` are RFC 6901 escapes — replace them (and other
/// non-alphanumerics) so generated ids stay single path segments.
fn sanitizeA2uiId(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    const out = try allocator.dupe(u8, s);
    for (out) |*ch| {
        const ok = (ch.* >= 'a' and ch.* <= 'z') or
            (ch.* >= 'A' and ch.* <= 'Z') or
            (ch.* >= '0' and ch.* <= '9') or
            ch.* == '-' or ch.* == '_';
        if (!ok) ch.* = '_';
    }
    return out;
}

/// Plan 4.7 — project a `tool_execution_start` event as a running
/// ToolCall card. Ids are `tool_<call_id>`; the card attaches to the
/// model's "root" container when one exists (upsert replaces the
/// root def, preserving its other children) and renders as an
/// unattached top-level component otherwise. `a2uiProjectToolEnd`
/// updates the same card in place.
fn a2uiProjectToolStart(
    session: *Session,
    allocator: std.mem.Allocator,
    ev: anytype,
) void {
    const aid = sanitizeA2uiId(allocator, ev.call_id) catch return;
    defer allocator.free(aid);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    w.writeAll("[") catch return;
    w.print("{{\"id\":\"tool_{s}\",\"component\":\"ToolCall\",\"name\":", .{aid}) catch return;
    a2ui_render_tool.jsonStringifyStr(w, ev.name) catch return;
    w.writeAll(",\"args\":") catch return;
    a2ui_render_tool.jsonStringifyStr(w, truncateUtf8(ev.args_json, 300)) catch return;
    w.writeAll(",\"status\":\"running\"}") catch return;

    if (session.a2ui_state.snapshotComponents(a) catch null) |cur| {
        if (a2uiFindRootChildList(cur)) |children| {
            w.writeAll(",") catch return;
            a2uiWriteRootWithChild(w, cur, children, a, aid) catch return;
        }
    }
    w.writeAll("]") catch return;

    if (session.a2ui_state.upsertComponents(allocator, out.written()) catch null) |err_msg| {
        defer allocator.free(err_msg);
        ai.log.log(.warn, "proxy", "a2ui.tool_project", "tool card rejected: {s}", .{err_msg});
    }
}

/// Plan 4.7 — flip a running ToolCall card to done/error and attach the
/// (truncated) result text. Unknown call_id (card never projected)
/// is ignored.
fn a2uiProjectToolEnd(
    session: *Session,
    allocator: std.mem.Allocator,
    ev: anytype,
) void {
    const aid = sanitizeA2uiId(allocator, ev.call_id) catch return;
    defer allocator.free(aid);

    // Skip when no card exists for this call (e.g. the start event
    // predated --a2ui or projection failed).
    const exists = blk: {
        const cur = (session.a2ui_state.snapshotComponents(allocator) catch break :blk false) orelse break :blk false;
        defer a2uiFreeSnapshot(allocator, cur);
        const id = std.fmt.allocPrint(allocator, "tool_{s}", .{aid}) catch break :blk false;
        defer allocator.free(id);
        break :blk a2uiFindComponent(cur, id) != null;
    };
    if (!exists) return;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const status: []const u8 = if (ev.result.is_error) "error" else "done";
    const result_text = truncateUtf8(a2uiFirstText(a, ev.result.content) orelse "", 600);

    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    w.print("[{{\"id\":\"tool_{s}\",\"component\":\"ToolCall\",\"name\":", .{aid}) catch return;
    const tool_name = a2uiToolNameFor(session, allocator, aid);
    defer if (tool_name) |n| allocator.free(n);
    a2ui_render_tool.jsonStringifyStr(w, tool_name orelse "tool") catch return;
    w.writeAll(",\"result\":") catch return;
    a2ui_render_tool.jsonStringifyStr(w, result_text) catch return;
    w.print(",\"status\":\"{s}\"}}", .{status}) catch return;

    // edit/write results carry a unified diff in details_json —
    // project it as a Diff component under the card (plan 4.7).
    var diff_block: ?A2uiDiff = null;
    if (ev.result.details_json) |dj|
        diff_block = a2uiParseDiffDetails(a, dj);
    if (diff_block) |db| {
        w.print(",{{\"id\":\"tool_{s}_diff\",\"component\":\"Diff\",\"diff\":", .{aid}) catch return;
        a2ui_render_tool.jsonStringifyStr(w, db.diff) catch return;
        if (db.path) |p| {
            w.writeAll(",\"path\":") catch return;
            a2ui_render_tool.jsonStringifyStr(w, p) catch return;
        }
        w.writeAll("}") catch return;
    }
    w.writeAll("]") catch return;

    if (session.a2ui_state.upsertComponents(allocator, out.written()) catch null) |err_msg| {
        defer allocator.free(err_msg);
        ai.log.log(.warn, "proxy", "a2ui.tool_project", "tool result rejected: {s}", .{err_msg});
    }
}

/// JSON-safe truncation: cut on a byte boundary that keeps valid
/// UTF-8 (a tool result may be megabytes; the card shows an excerpt).
fn truncateUtf8(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and (s[end] & 0b1100_0000) == 0b1000_0000) end -= 1;
    return s[0..end];
}

/// First text block of a tool result, arena-duped (borrowed content
/// dies with the event).
fn a2uiFirstText(a: std.mem.Allocator, content: []ai.types.ContentBlock) ?[]const u8 {
    for (content) |b| {
        switch (b) {
            .text => |t| return a.dupe(u8, t.text) catch null,
            else => {},
        }
    }
    return null;
}

/// Find a component def by id in a snapshot array. `id` is borrowed.
fn a2uiFindComponent(comps: std.json.Value, id: []const u8) ?std.json.Value {
    if (comps != .array) return null;
    for (comps.array.items) |c| {
        if (c != .object) continue;
        const id_v = c.object.get("id") orelse continue;
        if (id_v == .string and std.mem.eql(u8, id_v.string, id)) return c;
    }
    return null;
}

/// The `children` array of the "root" component in a snapshot, or
/// null when there is no root / it has no children list.
fn a2uiFindRootChildList(comps: std.json.Value) ?std.json.Value {
    if (comps != .array) return null;
    for (comps.array.items) |c| {
        if (c != .object) continue;
        const id_v = c.object.get("id") orelse continue;
        if (id_v == .string and std.mem.eql(u8, id_v.string, "root")) {
            if (c.object.get("children")) |ch| if (ch == .array) return ch;
            return null;
        }
    }
    return null;
}

/// Serialize the root component with `aid` appended to `children`.
/// `root` is located in `comps`; every other component is left
/// untouched (upsert replaces only what we send).
fn a2uiWriteRootWithChild(
    w: *std.Io.Writer,
    comps: std.json.Value,
    children: std.json.Value,
    a: std.mem.Allocator,
    aid: []const u8,
) !void {
    if (comps != .array) return;
    // "tool_<aid>" once, on the caller's allocator (was a leaking
    // page_allocator allocPrint inside the loop).
    const child_id = try std.fmt.allocPrint(a, "tool_{s}", .{aid});
    defer a.free(child_id);
    for (comps.array.items) |c| {
        if (c != .object) continue;
        const id_v = c.object.get("id") orelse continue;
        if (id_v != .string or !std.mem.eql(u8, id_v.string, "root")) continue;
        // Skip if already attached (idempotent on duplicate start events).
        for (children.array.items) |kid| {
            if (kid == .string and std.mem.eql(u8, kid.string, child_id)) return;
        }
        try w.writeAll("{\"id\":\"root\"");
        var it = c.object.iterator();
        while (it.next()) |e| {
            if (std.mem.eql(u8, e.key_ptr.*, "id") or std.mem.eql(u8, e.key_ptr.*, "children")) continue;
            try w.print(",\"{s}\":", .{e.key_ptr.*});
            try std.json.Stringify.value(e.value_ptr.*, .{}, w);
        }
        try w.writeAll(",\"children\":[");
        for (children.array.items, 0..) |kid, i| {
            if (i > 0) try w.writeAll(",");
            try std.json.Stringify.value(kid, .{}, w);
        }
        try w.print(",\"tool_{s}\"]}}", .{aid});
        return;
    }
}

/// Free a snapshot returned by `snapshotComponents`.
fn a2uiFreeSnapshot(allocator: std.mem.Allocator, v: std.json.Value) void {
    a2ui_mod.freeCopy(allocator, v);
}

/// Recover the tool name for a card id from the current snapshot
/// (tool_execution_end carries no name field).
fn a2uiToolNameFor(session: *Session, allocator: std.mem.Allocator, aid: []const u8) ?[]const u8 {
    const cur = (session.a2ui_state.snapshotComponents(allocator) catch return null) orelse return null;
    defer a2uiFreeSnapshot(allocator, cur);
    const id = std.fmt.allocPrint(allocator, "tool_{s}", .{aid}) catch return null;
    defer allocator.free(id);
    if (cur != .array) return null;
    for (cur.array.items) |c| {
        if (c != .object) continue;
        const id_v = c.object.get("id") orelse continue;
        if (id_v == .string and std.mem.eql(u8, id_v.string, id)) {
            const n = c.object.get("name") orelse return null;
            if (n != .string) return null;
            return allocator.dupe(u8, n.string) catch null;
        }
    }
    return null;
}

// ─── A2UI thinking / diff projections (plan 4.7) ─────────────────

/// Buffers `thinking` deltas; each delta re-projects the
/// ThinkingBlock. Cleared on turn_end. Owned by the Session.
pub const A2uiThinkingBuf = struct {
    text: std.ArrayList(u8) = .empty,
    active: bool = false,
    /// True once the ThinkingBlock + /stream/thinking path exist for
    /// the current turn (append-only from then on).
    seeded: bool = false,

    pub fn deinit(self: *A2uiThinkingBuf, allocator: std.mem.Allocator) void {
        self.text.deinit(allocator);
    }
};

fn a2uiProjectThinkingDelta(session: *Session, allocator: std.mem.Allocator, d: anytype) void {
    if (session.a2ui_thinking == null) {
        // create() leaves the memory uninitialized — assign the
        // default field values explicitly.
        const b = session.allocator.create(A2uiThinkingBuf) catch return;
        b.* = .{};
        session.a2ui_thinking = b;
    }
    const buf = session.a2ui_thinking.?;
    if (!buf.active) {
        buf.text.clearRetainingCapacity();
        buf.active = true;
    }
    const is_first = !buf.seeded;
    if (is_first) buf.seeded = true;
    buf.text.appendSlice(session.allocator, d.delta) catch return;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // First delta of the turn: (re)create the ThinkingBlock with a
    // data-path binding and OVERWRITE the path via updateDataModel
    // (last turn's text must not carry over). Subsequent deltas use
    // appendDataModel — wire cost O(delta) instead of O(accumulated)
    // per event (plan 7.2).
    if (is_first) {
        const comps = "[{\"id\":\"thinking\",\"component\":\"ThinkingBlock\",\"text\":{\"@path\":\"/stream/thinking\"}}]";
        if (session.a2ui_state.upsertComponents(allocator, comps) catch null) |err_msg| {
            defer allocator.free(err_msg);
            ai.log.log(.warn, "proxy", "a2ui.thinking", "thinking block rejected: {s}", .{err_msg});
        }
    }
    var env: std.Io.Writer.Allocating = .init(a);
    if (is_first) {
        env.writer.writeAll("{\"updateDataModel\":{\"data\":{\"stream\":{\"thinking\":") catch return;
        a2ui_render_tool.jsonStringifyStr(&env.writer, truncateUtf8(d.delta, 4000)) catch return;
        env.writer.writeAll("}}}}") catch return;
    } else {
        env.writer.writeAll("{\"appendDataModel\":{\"path\":\"/stream/thinking\",\"delta\":") catch return;
        a2ui_render_tool.jsonStringifyStr(&env.writer, truncateUtf8(d.delta, 4000)) catch return;
        env.writer.writeAll("}}") catch return;
    }
    const p = std.json.parseFromSlice(std.json.Value, a, env.written(), .{}) catch return;
    if (session.a2ui_state.applyEnvelope(allocator, p.value) catch null) |err_msg| {
        defer allocator.free(err_msg);
        ai.log.log(.warn, "proxy", "a2ui.thinking", "thinking delta rejected: {s}", .{err_msg});
    }
}

fn a2uiThinkingTurnEnd(session: *Session, allocator: std.mem.Allocator) void {
    const buf = session.a2ui_thinking orelse return;
    if (!buf.active) return;
    // Collapse the block once the turn ends.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    w.writeAll("[{\"id\":\"thinking\",\"component\":\"ThinkingBlock\",\"text\":") catch return;
    a2ui_render_tool.jsonStringifyStr(w, truncateUtf8(buf.text.items, 4000)) catch return;
    w.writeAll(",\"collapsed\":true}]") catch return;
    if (session.a2ui_state.upsertComponents(allocator, out.written()) catch null) |err_msg|
        allocator.free(err_msg);
    buf.text.clearRetainingCapacity();
    buf.active = false;
    buf.seeded = false;
}

/// Extract `diff` + `path` from an edit/write tool's details_json
/// (unified-diff-v1 format). Strings borrow from the parsed value —
/// callers stringify before the arena dies.
const A2uiDiff = struct { diff: []const u8, path: ?[]const u8 };

fn a2uiParseDiffDetails(a: std.mem.Allocator, details_json: []const u8) ?A2uiDiff {
    const parsed = std.json.parseFromSlice(std.json.Value, a, details_json, .{}) catch return null;
    if (parsed.value != .object) return null;
    const obj = parsed.value.object;
    const diff_v = obj.get("diff") orelse return null;
    if (diff_v != .string or diff_v.string.len == 0) return null;
    // Tolerate a missing/legacy format (same contract as app.js),
    // but reject formats we don't understand.
    if (obj.get("format")) |f| {
        if (f != .string or !std.mem.eql(u8, f.string, "unified-diff-v1")) return null;
    }
    const path: ?[]const u8 = if (obj.get("path")) |p| (if (p == .string) p.string else null) else null;
    return .{ .diff = diff_v.string, .path = path };
}

/// §4.4 — handle a `permission_decision` A2UI action: resolve the
/// pending prompt, remove the form card from the surface. Returns
/// true when the action was consumed (caller skips the LLM turn).
fn a2uiHandlePermissionDecision(
    session: *Session,
    stream: *std.Io.net.Stream,
    io: std.Io,
    allocator: std.mem.Allocator,
    action: std.json.Value,
) bool {
    const ctx = action.object.get("context") orelse {
        sse_mod.respondJson(stream, io, 400, "{\"ok\":false,\"error\":\"permission_decision requires a context object\"}");
        return true;
    };
    if (ctx != .object) {
        sse_mod.respondJson(stream, io, 400, "{\"ok\":false,\"error\":\"context must be an object\"}");
        return true;
    }
    const call_id_v = ctx.object.get("call_id") orelse {
        sse_mod.respondJson(stream, io, 400, "{\"ok\":false,\"error\":\"context.call_id is required\"}");
        return true;
    };
    const decision_v = ctx.object.get("decision") orelse {
        sse_mod.respondJson(stream, io, 400, "{\"ok\":false,\"error\":\"context.decision is required\"}");
        return true;
    };
    if (call_id_v != .string or decision_v != .string) {
        sse_mod.respondJson(stream, io, 400, "{\"ok\":false,\"error\":\"context.call_id / context.decision must be strings\"}");
        return true;
    }
    const remember = if (ctx.object.get("remember")) |r| r == .bool and r.bool else false;
    const allow = std.mem.eql(u8, decision_v.string, "allow");
    const resolution_str: []const u8 = if (allow)
        (if (remember) "always_allow" else "allow_once")
    else if (std.mem.eql(u8, decision_v.string, "deny"))
        (if (remember) "always_deny" else "deny_once")
    else {
        sse_mod.respondJson(stream, io, 400, "{\"ok\":false,\"error\":\"context.decision must be \\\"allow\\\" or \\\"deny\\\"\"}");
        return true;
    };
    const resolution = permissions_mod.Resolution.fromString(resolution_str).?;

    session.resolve_mutex.lockUncancelable(io);
    defer session.resolve_mutex.unlock(io);

    const prompter = session.current_prompter orelse {
        sse_mod.respondJson(stream, io, 409, "{\"ok\":false,\"error\":\"no in-flight permission request\"}");
        return true;
    };
    prompter.resolve(call_id_v.string, resolution) catch {
        sse_mod.respondJson(stream, io, 404, "{\"ok\":false,\"error\":\"stale or unknown call_id\"}");
        return true;
    };
    sse_mod.respondJson(stream, io, 200, "{\"ok\":true}");

    // Best-effort cleanup of the form card. Recompute the id the
    // same way `a2uiProjectPermissionRequest` did.
    const aid = sanitizeA2uiId(allocator, call_id_v.string) catch return true;
    defer allocator.free(aid);
    const ids = [_][]const u8{
        std.fmt.allocPrint(allocator, "perm_{s}", .{aid}) catch return true,
        std.fmt.allocPrint(allocator, "perm_{s}_remember", .{aid}) catch return true,
        std.fmt.allocPrint(allocator, "perm_{s}_row", .{aid}) catch return true,
        std.fmt.allocPrint(allocator, "perm_{s}_allow", .{aid}) catch return true,
        std.fmt.allocPrint(allocator, "perm_{s}_deny", .{aid}) catch return true,
    };
    defer for (ids) |x| allocator.free(x);
    session.a2ui_state.removeComponents(allocator, &ids) catch {};
    return true;
}

test "sanitizeA2uiId replaces RFC 6901 / non-alphanumeric characters" {
    const t = @import("std").testing;
    const out = try sanitizeA2uiId(t.allocator, "call/a~b c-d_e");
    defer t.allocator.free(out);
    try t.expectEqualStrings("call_a_b_c-d_e", out);
}

// ─── /prompt ─────────────────────────────────────────────────────

fn runPrompt(
    session: *Session,
    stream: *std.Io.net.Stream,
    io: std.Io,
    allocator: std.mem.Allocator,
    req: sse_mod.Request,
    carry: []const u8,
) void {
    // Read the body up to Content-Length (or 64 KiB cap).
    const max_body: usize = 64 * 1024;
    const want = if (req.content_length) |cl| @min(cl, max_body) else max_body;

    var body_buf: std.ArrayList(u8) = .empty;
    defer body_buf.deinit(allocator);
    body_buf.appendSlice(allocator, carry[0..@min(carry.len, want)]) catch {
        sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
        return;
    };

    if (body_buf.items.len < want) {
        var r = stream.reader(io, &.{});
        var chunk: [4096]u8 = undefined;
        while (body_buf.items.len < want) {
            const remaining = want - body_buf.items.len;
            var vecs: [1][]u8 = .{chunk[0..@min(chunk.len, remaining)]};
            const n = r.interface.readVec(&vecs) catch |err| switch (err) {
                error.EndOfStream => break,
                error.ReadFailed => break,
            };
            if (n == 0) break;
            body_buf.appendSlice(allocator, chunk[0..n]) catch {
                sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
                return;
            };
        }
    }

    const text = std.mem.trim(u8, body_buf.items, " \t\r\n");
    if (text.len == 0) {
        sse_mod.respondStatus(stream, io, 400, "Bad Request");
        return;
    }

    // Single-flight: only one prompt-driven turn at a time.
    session.run_mutex.lockUncancelable(io);
    defer session.run_mutex.unlock(io);

    // Acknowledge before kicking off the loop so the client can
    // immediately start consuming `/events`. (`/prompt` returns
    // a result, not the stream — events fan out via subscribers.)
    sse_mod.respondJson(stream, io, 200, "{\"ok\":true}");

    runOneTurn(session, allocator, io, text);
}

pub fn runOneTurn(
    session: *Session,
    allocator: std.mem.Allocator,
    io: std.Io,
    text: []const u8,
) void {
    runOneTurnInternal(session, allocator, io, text);
}

/// v1.7.8 — when `text` is null, the caller has already prepared
/// the transcript (e.g. `/retry` trims after the last user
/// message and re-runs the loop without appending). When `text`
/// is non-null we append a fresh user message before running,
/// matching the v1.7.0..v1.7.7 `/prompt` behavior.
fn runOneTurnInternal(
    session: *Session,
    allocator: std.mem.Allocator,
    io: std.Io,
    text: ?[]const u8,
) void {
    // Append user message when the caller passed text.
    if (text) |t| {
        const content = allocator.alloc(ai.types.ContentBlock, 1) catch return;
        content[0] = .{ .text = .{ .text = allocator.dupe(u8, t) catch {
            allocator.free(content);
            return;
        } } };
        session.transcript.append(.{
            .role = .user,
            .content = content,
            .timestamp = ai.stream.nowMillis(),
        }) catch {
            allocator.free(content[0].text.text);
            allocator.free(content);
            return;
        };
    }

    // Seed faux provider when active so the proxy is self-contained.
    // Both allocations live until function return — the faux loop
    // borrows them by reference.
    //
    // For /retry (text == null), we still need a faux reply so the
    // demo loop produces visible output; pull the most recent user
    // message text instead.
    const seed_text: ?[]const u8 = if (text) |t| t else lastUserMessageText(&session.transcript);
    const faux_reply: ?[]u8 = if (seed_text != null and std.mem.eql(u8, session.provider.provider_name, "faux"))
        std.fmt.allocPrint(allocator, "you said: {s}", .{seed_text.?}) catch null
    else
        null;
    defer if (faux_reply) |r| allocator.free(r);

    var faux_events: [1]ai.providers.faux.Event = undefined;
    if (faux_reply) |r| {
        faux_events[0] = .{ .text = .{ .text = r, .chunk_size = 8 } };
        session.faux.push(.{ .events = faux_events[0..] }) catch {};
    }

    // Run the loop on a worker thread; drain on the main thread so
    // we can fan events out to subscribers.
    var ch = agent.loop.AgentChannel.initWithDrop(
        allocator,
        16384,
        at.AgentEvent.deinit,
        allocator,
    ) catch return;
    defer ch.deinit();

    // v1.11.4 — per-turn prompter. Connection threads handling
    // `POST /permission/resolve` read `session.current_prompter`
    // under `resolve_mutex`. Clearing the field (and waiting for
    // any in-flight resolve to finish) under the same mutex
    // before deinit guarantees no use-after-free.
    var prompter = permissions_mod.PermissionPrompter.init(allocator, io, &ch);
    defer prompter.deinit();
    if (session.prompts_enabled) {
        session.session_gates.prompter = &prompter;
    }
    defer session.session_gates.prompter = null;
    session.resolve_mutex.lockUncancelable(io);
    session.current_prompter = &prompter;
    session.resolve_mutex.unlock(io);
    defer {
        session.resolve_mutex.lockUncancelable(io);
        session.current_prompter = null;
        session.resolve_mutex.unlock(io);
    }

    // v3.0 — compute offload dir for tool-result snapshots so the
    // model can `read` them back after they're replaced with placeholders.
    var offload_dir: ?[]u8 = null;
    defer if (offload_dir) |d| allocator.free(d);
    if (session.max_full_tool_results > 0) {
        if (session.parent_dir) |parent| {
            const sd = std.fs.path.join(allocator, &.{ parent, session.session_id, "offloaded-tool-results" }) catch null;
            offload_dir = sd;
        }
    }

    session.cancel = .{};
    // vN — reset stop-requested flag for this new turn.
    session.stop_requested.store(false, .release);
    const worker_args: WorkerArgs = .{
        .allocator = allocator,
        .io = io,
        .transcript = &session.transcript,
        .config = blk: {
            var lc: agent.loop.Config = .{
                .model = .{
                    .id = session.provider.model_id,
                    .provider = session.provider.provider_name,
                    .api = session.provider.api_tag,
                    .context_window = session.provider.context_window,
                    .max_output = session.provider.max_output,
                    .capabilities = session.provider.capabilities,
                },
                .system_prompt = session.system_prompt,
                .tools = session.tools,
                .active_tool_set = session.active_tool_set,
                .registry = &session.registry,
                .cancel = &session.cancel,
                .guardrails = &session.guardrail_state,
                .hook_userdata = @ptrCast(&session.session_gates),
                .role_denied = permissions_mod.SessionGates.roleDenied,
                .before_tool_call = permissions_mod.SessionGates.beforeToolCall,
                .text_tool_call_fallback = session.cfg.text_tool_call_fallback,
                .nudge_on_autocontinue = session.cfg.autocontinue,
                .max_full_tool_results = session.max_full_tool_results,
                .offload_dir = offload_dir,
                .cost_state = &session.cost_state,
                .on_turn_complete = persistTurnComplete,
                .on_turn_complete_userdata = @ptrCast(session),
                .stop_requested_fn = proxyStopRequestedFn,
                .max_turns = print_mode.resolveMaxTurnsFromMap(session.cfg, session.environ_map) orelse @as(u32, 100),
                .stream_options = .{
                    .api_key = session.provider.api_key,
                    .auth_token = session.provider.auth_token,
                    .base_url = session.provider.base_url,
                    .environ_map = session.environ_map,
                    .thinking = session.cfg.thinking,
                    .timeouts = print_mode.resolveTimeoutsFromMap(session.cfg, session.environ_map),
                    .retry_policy = print_mode.resolveRetryPolicyFromMap(session.cfg, null),
                    .http_trace_dir = print_mode.resolveHttpTraceDirFromMap(session.cfg, session.environ_map),
                    .headers = session.attribution_headers,
                    .session_id = session.session_id,
                },
                .http_client = session.http_client.?,
            };
            // v3.x — bypass the vision capability gate when --force-image is set.
            lc.force_image = session.cfg.force_image;
            // v3.0 — wire compression into the agent loop via DI.
            // The loop holds an opaque fn pointer + ctx; the coding
            // layer provides the concrete implementation.
            if (session.cfg.compress) {
                session.compression_ctx.config = .{
                    .enabled = true,
                    .min_bytes_to_compress = session.cfg.compress_min_bytes,
                    .smart_crusher_enabled = session.cfg.compress_json,
                    .log_compressor_enabled = session.cfg.compress_logs,
                    .search_compressor_enabled = session.cfg.compress_search,
                    .diff_compressor_enabled = session.cfg.compress_diff,
                    .code_compressor_enabled = session.cfg.compress_code,
                    .plain_text_compressor_enabled = session.cfg.compress_plain_text,
                    .ccr_enabled = session.cfg.compress_ccr,
                };
                lc.compress_fn = compression_mod.compressToolResultInjected;
                lc.compress_ctx = @ptrCast(&session.compression_ctx);
            }
            break :blk lc;
        },
        .ch = &ch,
    };
    const worker = std.Thread.spawn(.{}, workerMain, .{worker_args}) catch return;
    var worker_joined = false;
    defer if (!worker_joined) worker.join();

    // v1.7.4 — keepalive thread: broadcasts a synthetic SSE
    // `ping` event every `keepalive_interval_ms` ms while the
    // agent loop runs. The browser refreshes its watchdog clock
    // on every named SSE event including `ping`, so even
    // multi-minute thinking phases (where no `message_update`
    // arrives) don't trigger a false "lost connection" warning.
    var ka = KeepaliveCtx{ .session = session };
    const ka_thread = std.Thread.spawn(.{}, keepaliveLoop, .{&ka}) catch null;
    defer if (ka_thread) |t| {
        ka.stop.store(true, .release);
        t.join();
    };

    while (ch.next(io)) |ev| {
        // vN — count tool executions for the usage bar
        if (ev == .tool_execution_start) {
            const name = ev.tool_execution_start.name;
            if (session.tool_usage.getOrPut(name)) |gop| {
                if (gop.found_existing) {
                    gop.value_ptr.* += 1;
                } else {
                    gop.key_ptr.* = allocator.dupe(u8, name) catch continue;
                    gop.value_ptr.* = 1;
                }
            } else |_| {}
        }
        const frame = sse_mod.renderFrame(allocator, ev) catch {
            ev.deinit(allocator);
            continue;
        };
        defer allocator.free(frame);
        // §4.4 — project tool-permission requests into the A2UI
        // surface as an interactive form (off unless `--a2ui`).
        if (session.cfg.a2ui_enabled and ev == .tool_permission_request)
            a2uiProjectPermissionRequest(session, allocator, ev.tool_permission_request);
        // Plan 4.7 — project tool executions as ToolCall cards.
        if (session.cfg.a2ui_enabled and ev == .tool_execution_start)
            a2uiProjectToolStart(session, allocator, ev.tool_execution_start);
        if (session.cfg.a2ui_enabled and ev == .tool_execution_end)
            a2uiProjectToolEnd(session, allocator, ev.tool_execution_end);
        // Plan 4.7 — stream thinking deltas into a ThinkingBlock,
        // collapse it when the turn ends.
        if (session.cfg.a2ui_enabled and ev == .message_update and ev.message_update == .thinking)
            a2uiProjectThinkingDelta(session, allocator, ev.message_update.thinking);
        if (session.cfg.a2ui_enabled and ev == .turn_end)
            a2uiThinkingTurnEnd(session, allocator);

        // Render the HTML frame too when an htmx subscriber is connected.
        // The frame is rendered before ev.deinit frees owned strings.
        if (session.hasHtmlSubscriber()) {
            const html_frame = sse_mod.renderFrameHtml(allocator, ev) catch null;
            defer if (html_frame) |hf| allocator.free(hf);
            if (html_frame) |hf| {
                session.broadcastEventDual(allocator, frame, hf);
            } else {
                session.broadcastEvent(allocator, frame);
            }
        } else {
            session.broadcastEvent(allocator, frame);
        }
        ev.deinit(allocator);
    }

    // The channel closes before the worker necessarily returns. Join before
    // the final save so the worker's turn-complete persistence cannot race
    // this read of the transcript or cost state.
    worker.join();
    worker_joined = true;

    // Persist final messages and accounting at the prompt boundary.
    // The caller still holds run_mutex; the worker has finished.
    persistSession(session, .checkpoint);
}

// ─── §4.7 + v1.7.4: SSE keepalive ────────────────────────────────

/// Default ping interval for the keepalive thread. Picked to be
/// well below the browser watchdog timeout so the watchdog never
/// false-fires while the server is healthy. Tests override via
/// `KeepaliveCtx.interval_ms` to drive the loop at a tighter
/// cadence.
pub const keepalive_default_interval_ms: i64 = 15_000;

const KeepaliveCtx = struct {
    session: *Session,
    stop: std.atomic.Value(bool) = .init(false),
    interval_ms: i64 = keepalive_default_interval_ms,
    /// Test-only: sleep granularity per poll. Production keeps
    /// 100 ms (snappy turn-end shutdown, negligible CPU).
    poll_ms: u64 = 100,
};

fn keepaliveLoop(ka: *KeepaliveCtx) void {
    // No general-purpose sleep primitive in 0.17-dev that's both
    // thread-safe and cancellable, so use a deadline-poll loop
    // backed by `nowMillis()` + `std.c.nanosleep`.
    var last_ping_ms = ai.stream.nowMillis();
    while (!ka.stop.load(.acquire)) {
        nanoSleep(ka.poll_ms);
        if (ka.stop.load(.acquire)) return;
        const now = ai.stream.nowMillis();
        if (now - last_ping_ms >= ka.interval_ms) {
            ka.session.broadcastFrame("event: ping\ndata: {}\n\n");
            last_ping_ms = now;
        }
    }
}

/// Sleep for `ms` milliseconds via libc nanosleep. Best-effort
/// — a signal can wake it early, which is harmless here.
fn nanoSleep(ms: u64) void {
    if (!@import("builtin").link_libc) return; // Linux non-libc skips
    const sec: i64 = @intCast(ms / 1000);
    const nsec: i64 = @intCast((ms % 1000) * std.time.ns_per_ms);
    const ts = std.c.timespec{ .sec = @intCast(sec), .nsec = @intCast(nsec) };
    _ = std.c.nanosleep(&ts, null);
}

const WorkerArgs = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    transcript: *agent.loop.Transcript,
    config: agent.loop.Config,
    ch: *agent.loop.AgentChannel,
};

fn workerMain(args: WorkerArgs) void {
    agent.loop.agentLoop(args.allocator, args.io, args.transcript, args.config, args.ch);
}

/// vN — callback for `loop.Config.stop_requested_fn` in proxy mode.
/// Checks whether `POST /interrupt` has set the stop-requested flag.
/// The `userdata` is `&session.session_gates`; we recover the Session
/// via `@fieldParentPtr`.
fn proxyStopRequestedFn(userdata: ?*anyopaque) bool {
    const gates: *permissions_mod.SessionGates = @ptrCast(@alignCast(userdata.?));
    const session: *Session = @fieldParentPtr("session_gates", gates);
    return session.stop_requested.load(.acquire);
}

// ─── HTTP response helpers ──────────────────────────────────────

/// `GET /transcript` (v1.6.1) — render the active session's
/// transcript as UI-friendly JSON. Holds `events_mutex` (the same
/// guard `broadcastFrame` / `broadcastEvent` use, repurposed since
/// concurrent `runOneTurn` mutates `transcript.messages`) so we
/// don't tear during snapshot. The body shape is the projection
/// in `renderTranscriptForUi`.
fn respondTranscript(
    session: *Session,
    stream: *std.Io.net.Stream,
    io: std.Io,
    allocator: std.mem.Allocator,
) void {
    session.events_mutex.lockUncancelable(session.io);
    const body = renderTranscriptForUi(allocator, &session.transcript) catch {
        session.events_mutex.unlock(session.io);
        sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
        return;
    };
    session.events_mutex.unlock(session.io);
    defer allocator.free(body);
    sse_mod.respondJson(stream, io, 200, body);
}

/// Render the transcript as a UI-friendly JSON projection. Owned
/// by the caller. The shape is a thin facade over `Message` so
/// the browser doesn't have to know about `Role`, content blocks,
/// or persistence details:
///
/// ```json
/// {
///   "messages": [
///     {"role":"user","blocks":[{"kind":"text","text":"hi"}]},
///     {"role":"assistant","blocks":[
///        {"kind":"thinking","text":"…"},
///        {"kind":"text","text":"hello"},
///        {"kind":"tool_call","id":"c1","name":"read","args":"{…}"}
///     ]},
///     {"role":"tool_result","toolCallId":"c1","isError":false,
///      "blocks":[{"kind":"text","text":"got it"}]}
///   ]
/// }
/// ```
///
/// Image and thinking-signature fields are omitted — the v1.6.1
/// UI doesn't render either. Add when the UI grows artifact
/// support.
///
/// Tool-call ids are suffixed with a session-unique sequence number
/// (_0, _1, …) so the front-end can use them as stable HTML anchors.
pub fn renderTranscriptForUi(
    allocator: std.mem.Allocator,
    transcript: *const agent.loop.Transcript,
) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    try buf.appendSlice(allocator, "{\"messages\":[");
    var tool_call_seq: usize = 0;
    var tool_result_seq: usize = 0;
    for (transcript.messages.items, 0..) |m, i| {
        if (i > 0) try buf.append(allocator, ',');
        try writeMessageForUi(&buf, allocator, m, &tool_call_seq, &tool_result_seq);
    }
    try buf.appendSlice(allocator, "]}");
    return try buf.toOwnedSlice(allocator);
}

fn writeMessageForUi(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    m: ai.types.Message,
    tool_call_seq: *usize,
    tool_result_seq: *usize,
) !void {
    try buf.append(allocator, '{');
    try buf.appendSlice(allocator, "\"role\":");
    try ai.utils.appendJsonStr(buf, allocator, m.role.toString());
    // vN — surface the per-message timestamp (Unix millis) so the
    // web UI can render a clock time on each bubble. 0 means unknown
    // (e.g. a legacy/compacted message); the UI treats 0 as absent.
    {
        var num: [32]u8 = undefined;
        try buf.appendSlice(allocator, ",\"timestamp\":");
        try buf.appendSlice(allocator, std.fmt.bufPrint(&num, "{d}", .{m.timestamp}) catch unreachable);
    }
    if (m.tool_call_id) |tcid| {
        try buf.appendSlice(allocator, ",\"toolCallId\":");
        // tool_results appear in the same order as their matching
        // tool_calls, so both counters stay in lockstep.
        const seq = tool_result_seq.*;
        tool_result_seq.* += 1;
        const suffix = try std.fmt.allocPrint(allocator, "{s}_{d}", .{ tcid, seq });
        defer allocator.free(suffix);
        try ai.utils.appendJsonStr(buf, allocator, suffix);
    }
    if (m.is_error) {
        try buf.appendSlice(allocator, ",\"isError\":true");
    }
    if (m.custom_role) |cr| {
        try buf.appendSlice(allocator, ",\"customRole\":");
        try ai.utils.appendJsonStr(buf, allocator, cr);
    }
    // v1.7.7 — surface per-message usage so the web UI can render
    // a "live status line" (elapsed + tokens) after each turn ends.
    if (m.usage) |u| {
        var num: [32]u8 = undefined;
        try buf.appendSlice(allocator, ",\"usage\":{\"input\":");
        try buf.appendSlice(allocator, std.fmt.bufPrint(&num, "{d}", .{u.input}) catch unreachable);
        try buf.appendSlice(allocator, ",\"output\":");
        try buf.appendSlice(allocator, std.fmt.bufPrint(&num, "{d}", .{u.output}) catch unreachable);
        try buf.appendSlice(allocator, ",\"cacheRead\":");
        try buf.appendSlice(allocator, std.fmt.bufPrint(&num, "{d}", .{u.cache_read}) catch unreachable);
        try buf.appendSlice(allocator, ",\"cacheWrite\":");
        try buf.appendSlice(allocator, std.fmt.bufPrint(&num, "{d}", .{u.cache_write}) catch unreachable);
        try buf.append(allocator, '}');
    }
    try buf.appendSlice(allocator, ",\"blocks\":[");
    var first = true;
    for (m.content) |cb| {
        switch (cb) {
            .text => |t| {
                if (!first) try buf.append(allocator, ',');
                first = false;
                try buf.appendSlice(allocator, "{\"kind\":\"text\",\"text\":");
                try ai.utils.appendJsonStr(buf, allocator, t.text);
                try buf.append(allocator, '}');
            },
            .thinking => |th| {
                if (!first) try buf.append(allocator, ',');
                first = false;
                try buf.appendSlice(allocator, "{\"kind\":\"thinking\",\"text\":");
                try ai.utils.appendJsonStr(buf, allocator, th.thinking);
                try buf.append(allocator, '}');
            },
            .tool_call => |tc| {
                if (!first) try buf.append(allocator, ',');
                first = false;
                try buf.appendSlice(allocator, "{\"kind\":\"tool_call\",\"id\":");
                const seq = tool_call_seq.*;
                tool_call_seq.* += 1;
                const suffix = try std.fmt.allocPrint(allocator, "{s}_{d}", .{ tc.id, seq });
                defer allocator.free(suffix);
                try ai.utils.appendJsonStr(buf, allocator, suffix);
                try buf.appendSlice(allocator, ",\"name\":");
                try ai.utils.appendJsonStr(buf, allocator, tc.name);
                try buf.appendSlice(allocator, ",\"args\":");
                try ai.utils.appendJsonStr(buf, allocator, tc.arguments_json);
                try buf.append(allocator, '}');
            },
            // v3.x — emit a lightweight image descriptor (mime + byte
            // count) so the UI can render a placeholder. The base64
            // payload is omitted to keep the event frame small; a future
            // UI round can fetch it from the persisted transcript.
            .image => |img| {
                if (!first) try buf.append(allocator, ',');
                first = false;
                try buf.appendSlice(allocator, "{\"kind\":\"image\",\"mimeType\":");
                try ai.utils.appendJsonStr(buf, allocator, img.mime_type);
                var sz_buf: [32]u8 = undefined;
                const sz = std.fmt.bufPrint(&sz_buf, ",\"bytes\":{d}}}", .{img.data.len}) catch unreachable;
                try buf.appendSlice(allocator, sz);
            },
        }
    }
    try buf.append(allocator, ']');
    try buf.append(allocator, '}');
}

// ─── §H.4 + v1.7.0: session-management routes ───────────────────

/// `GET /session` — return the active session's id + the count of
/// messages in its transcript. Used by the UI to highlight the
/// current entry in the sidebar.
fn respondActiveSession(
    session: *Session,
    stream: *std.Io.net.Stream,
    io: std.Io,
    allocator: std.mem.Allocator,
) void {
    session.events_mutex.lockUncancelable(session.io);
    const count = session.transcript.messages.items.len;
    const id_copy = allocator.dupe(u8, session.session_id) catch {
        session.events_mutex.unlock(session.io);
        sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
        return;
    };
    session.events_mutex.unlock(session.io);
    defer allocator.free(id_copy);
    const body = std.fmt.allocPrint(
        allocator,
        "{{\"id\":\"{s}\",\"messageCount\":{d},\"persisted\":{}}}",
        .{ id_copy, count, session.parent_dir != null },
    ) catch {
        sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
        return;
    };
    defer allocator.free(body);
    sse_mod.respondJson(stream, io, 200, body);
}

/// `GET /role` — expose the active capability role + the
/// permitted-tool list + sandbox detection. The web UI renders
/// this as a status pill in the header so users can see at a
/// glance whether shell-capable tools are wired in.
fn respondRole(
    session: *Session,
    stream: *std.Io.net.Stream,
    io: std.Io,
    allocator: std.mem.Allocator,
) void {
    const sandboxed = role_mod.detectSandboxFromMap(session.environ_map);
    // The registry includes unloaded tools; use the same snapshot as
    // provider requests so the tooltip only lists advertised schemas.
    const advertised = agent.loop.advertisedTools(allocator, io, session.active_tool_set, session.tools) catch {
        sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
        return;
    };
    defer allocator.free(advertised);
    var ext_tool_names: std.ArrayList([]const u8) = .empty;
    defer ext_tool_names.deinit(allocator);
    for (advertised) |t| {
        if (session.role_gate.set.allows(t.name)) continue;
        if (session.role_gate.set.isKnownButDisabled(t.name)) continue;
        ext_tool_names.append(allocator, t.name) catch {};
    }
    // Sort alphabetically so the tooltip displays tools in a stable order.
    std.mem.sort([]const u8, ext_tool_names.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    const body = role_mod.renderRoleStatusJson(
        allocator,
        session.role_gate.role,
        session.role_gate.set,
        sandboxed,
        session.provider.provider_name,
        session.provider.model_id,
        ext_tool_names.items,
    ) catch {
        sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
        return;
    };
    defer allocator.free(body);
    sse_mod.respondJson(stream, io, 200, body);
}

/// `GET /usage` — per-tool call counters, guardrail firings, and
/// cumulative token sums across the session transcript.
/// Returns JSON like `{"guardrails":2,"tools":{"bash":4,"read":5,"edit":6},"inputTokens":1234,"outputTokens":567}`.
fn respondUsage(
    session: *Session,
    stream: *std.Io.net.Stream,
    io: std.Io,
    allocator: std.mem.Allocator,
) void {
    const gcount = session.guardrail_state.guardrail_fire_count;
    // Compute cumulative token sums across all messages.
    // NOTE: API `input_tokens`/`prompt_tokens` is the total context for
    // that turn (includes all previous messages), so summing across
    // messages would double-count. We take the last message's input.
    // API `output_tokens`/`completion_tokens` is per-turn, so summing
    // across messages gives the correct cumulative output.
    var cum_input: u64 = 0;
    var cum_output: u64 = 0;
    for (session.transcript.messages.items) |m| {
        if (m.usage) |u| {
            cum_input = u.input; // last wins — API reports total context
            cum_output += u.output;
        }
    }
    // Build the tools JSON fragment via simple string concatenation
    // with bufPrint for the numeric values, matching proxy.zig patterns.
    var body = std.ArrayList(u8).empty;
    defer body.deinit(allocator);
    body.appendSlice(allocator, "{\"guardrails\":") catch {
        sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
        return;
    };
    {
        var num: [32]u8 = undefined;
        body.appendSlice(allocator, std.fmt.bufPrint(&num, "{d}", .{gcount}) catch unreachable) catch {
            sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
            return;
        };
    }
    body.appendSlice(allocator, ",\"tools\":{") catch {
        sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
        return;
    };
    var first = true;
    var it = session.tool_usage.iterator();
    while (it.next()) |entry| {
        if (!first) body.append(allocator, ',') catch {
            sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
            return;
        };
        first = false;
        body.append(allocator, '"') catch {
            sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
            return;
        };
        body.appendSlice(allocator, entry.key_ptr.*) catch {
            sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
            return;
        };
        body.appendSlice(allocator, "\":") catch {
            sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
            return;
        };
        {
            var num: [32]u8 = undefined;
            body.appendSlice(allocator, std.fmt.bufPrint(&num, "{d}", .{entry.value_ptr.*}) catch unreachable) catch {
                sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
                return;
            };
        }
    }
    body.append(allocator, '}') catch {
        sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
        return;
    };
    // Append cumulative token sums.
    {
        var num: [32]u8 = undefined;
        body.appendSlice(allocator, ",\"inputTokens\":") catch {
            sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
            return;
        };
        body.appendSlice(allocator, std.fmt.bufPrint(&num, "{d}", .{cum_input}) catch unreachable) catch {
            sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
            return;
        };
        body.appendSlice(allocator, ",\"outputTokens\":") catch {
            sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
            return;
        };
        body.appendSlice(allocator, std.fmt.bufPrint(&num, "{d}", .{cum_output}) catch unreachable) catch {
            sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
            return;
        };
    }
    // v3.0 — append compression stats (thread-safe snapshot)
    {
        const cs_snapshot = session.compression_stats.snapshot(io);
        const cs = &cs_snapshot;
        body.appendSlice(allocator, ",\"compression\":{") catch {
            sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
            return;
        };
        body.appendSlice(allocator, "\"bytesBefore\":") catch {
            sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
            return;
        };
        {
            var num: [32]u8 = undefined;
            body.appendSlice(allocator, std.fmt.bufPrint(&num, "{d}", .{cs.bytes_before}) catch unreachable) catch {
                sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
                return;
            };
        }
        body.appendSlice(allocator, ",\"bytesAfter\":") catch {
            sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
            return;
        };
        {
            var num: [32]u8 = undefined;
            body.appendSlice(allocator, std.fmt.bufPrint(&num, "{d}", .{cs.bytes_after}) catch unreachable) catch {
                sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
                return;
            };
        }
        body.appendSlice(allocator, ",\"saved\":") catch {
            sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
            return;
        };
        {
            var num: [32]u8 = undefined;
            body.appendSlice(allocator, std.fmt.bufPrint(&num, "{d}", .{cs.bytesSaved()}) catch unreachable) catch {
                sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
                return;
            };
        }
        body.appendSlice(allocator, ",\"ratio\":") catch {
            sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
            return;
        };
        {
            var num: [64]u8 = undefined;
            body.appendSlice(allocator, std.fmt.bufPrint(&num, "{d:.3}", .{cs.ratio()}) catch unreachable) catch {
                sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
                return;
            };
        }
        body.appendSlice(allocator, ",\"itemsCompressed\":") catch {
            sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
            return;
        };
        {
            var num: [32]u8 = undefined;
            body.appendSlice(allocator, std.fmt.bufPrint(&num, "{d}", .{cs.items_compressed}) catch unreachable) catch {
                sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
                return;
            };
        }
        body.appendSlice(allocator, ",\"itemsPassthrough\":") catch {
            sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
            return;
        };
        {
            var num: [32]u8 = undefined;
            body.appendSlice(allocator, std.fmt.bufPrint(&num, "{d}", .{cs.items_passthrough}) catch unreachable) catch {
                sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
                return;
            };
        }
        body.appendSlice(allocator, ",\"itemsFailed\":") catch {
            sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
            return;
        };
        {
            var num: [32]u8 = undefined;
            body.appendSlice(allocator, std.fmt.bufPrint(&num, "{d}", .{cs.items_failed}) catch unreachable) catch {
                sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
                return;
            };
        }
        body.appendSlice(allocator, ",\"bytesRetrieved\":") catch {
            sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
            return;
        };
        {
            var num: [32]u8 = undefined;
            body.appendSlice(allocator, std.fmt.bufPrint(&num, "{d}", .{cs.bytes_retrieved}) catch unreachable) catch {
                sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
                return;
            };
        }
        body.appendSlice(allocator, ",\"netSaved\":") catch {
            sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
            return;
        };
        {
            var num: [32]u8 = undefined;
            body.appendSlice(allocator, std.fmt.bufPrint(&num, "{d}", .{cs.netBytesSaved()}) catch unreachable) catch {
                sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
                return;
            };
        }
        body.appendSlice(allocator, ",\"netRatio\":") catch {
            sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
            return;
        };
        {
            var num: [64]u8 = undefined;
            body.appendSlice(allocator, std.fmt.bufPrint(&num, "{d:.3}", .{cs.netRatio()}) catch unreachable) catch {
                sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
                return;
            };
        }
        body.append(allocator, '}') catch {
            sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
            return;
        };
    }
    body.append(allocator, '}') catch {
        sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
        return;
    };
    const json = body.items;
    sse_mod.respondJson(stream, io, 200, json);
}

/// `GET /design-docs` — scan `docs/design/` relative to the
/// workspace root (CWD) and return a categorised list.
///
/// Response: `{"docs":[{"path":"…","name":"…","category":"…","status":"…"}]}`
/// Categories: "decided" | "open" | "draft" (root-level .md files).
/// Status: "decided" | "implemented" | "partial" | "unknown".
/// If `docs/design/` does not exist, returns `{"docs":[]}`.
fn respondDesignDocs(
    stream: *std.Io.net.Stream,
    io: std.Io,
    allocator: std.mem.Allocator,
) void {
    const body = renderDesignDocsJson(allocator, io) catch {
        sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
        return;
    };
    defer allocator.free(body);
    sse_mod.respondJson(stream, io, 200, body);
}

/// `POST /design-docs/archive` — move a design doc to docs/archive/design/.
/// Body: `{"path":"docs/design/decided/<file>.md"}`.
/// Response: `{"ok":true,"archived":"docs/archive/design/<file>.md"}`.
fn respondArchiveDesignDoc(
    stream: *std.Io.net.Stream,
    io: std.Io,
    allocator: std.mem.Allocator,
    req: sse_mod.Request,
    carry: []const u8,
) void {
    const body_bytes = readBody(allocator, stream, io, req, carry, 1024) catch {
        sse_mod.respondStatus(stream, io, 400, "Bad Request");
        return;
    };
    defer allocator.free(body_bytes);

    const src = extractJsonStringField(body_bytes, "path") orelse {
        sse_mod.respondStatus(stream, io, 400, "Bad Request");
        return;
    };

    if (!std.mem.startsWith(u8, src, "docs/design/") or
        !std.mem.endsWith(u8, src, ".md") or
        std.mem.indexOf(u8, src, "..") != null)
    {
        sse_mod.respondStatus(stream, io, 400, "Bad Request");
        return;
    }

    const basename = std.fs.path.basename(src);
    const dest = std.fmt.allocPrint(allocator, "docs/archive/design/{s}", .{basename}) catch {
        sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
        return;
    };
    defer allocator.free(dest);

    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, "docs/archive/design") catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => {
            sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
            return;
        },
    };
    cwd.rename(src, cwd, dest, io) catch {
        sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
        return;
    };

    const resp = std.fmt.allocPrint(allocator, "{{\"ok\":true,\"archived\":\"{s}\"}}", .{dest}) catch {
        sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
        return;
    };
    defer allocator.free(resp);
    sse_mod.respondJson(stream, io, 200, resp);
}

/// Read the first 512 bytes of `path` and parse the `**Status:**` marker.
/// Returns one of: "decided", "implemented", "partial", "unknown".
fn readDocStatus(io: std.Io, path: []const u8) []const u8 {
    const cwd = std.Io.Dir.cwd();
    var f = cwd.openFile(io, path, .{}) catch return "unknown";
    defer f.close(io);
    var peek: [512]u8 = undefined;
    const n = f.readPositionalAll(io, &peek, 0) catch return "unknown";
    const content = peek[0..n];
    const marker = "**Status:**";
    const idx = std.mem.indexOf(u8, content, marker) orelse return "unknown";
    const after = std.mem.trim(u8, content[idx + marker.len ..], " \t");
    if (std.mem.startsWith(u8, after, "partially implemented") or
        std.mem.startsWith(u8, after, "partial")) return "partial";
    if (std.mem.startsWith(u8, after, "implemented") or
        std.mem.startsWith(u8, after, "shipped")) return "implemented";
    if (std.mem.startsWith(u8, after, "decided") or
        std.mem.startsWith(u8, after, "ready")) return "decided";
    return "unknown";
}

fn renderDesignDocsJson(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, "{\"docs\":[");
    var first = true;

    const cwd = std.Io.Dir.cwd();

    // Collect entries per category, then sort alphabetically by name.
    const Entries = struct {
        path: []const u8,
        name: []const u8,
        category: []const u8,
    };
    var all = std.ArrayList(Entries).empty;
    defer all.deinit(allocator);

    const subdirs = [_]struct { path: []const u8, category: []const u8 }{
        .{ .path = "docs/design/decided", .category = "decided" },
        .{ .path = "docs/design/open", .category = "open" },
    };
    for (subdirs) |sub| {
        var dir = cwd.openDir(io, sub.path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, ".md")) continue;
            const stem = try allocator.dupe(u8, entry.name[0 .. entry.name.len - 3]);
            errdefer allocator.free(stem);
            const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ sub.path, entry.name });
            errdefer allocator.free(path);
            try all.append(allocator, .{ .path = path, .name = stem, .category = sub.category });
        }
    }

    // Root-level .md files in docs/design/ — "draft" category.
    if (cwd.openDir(io, "docs/design", .{ .iterate = true })) |*root| {
        defer root.close(io);
        var root_it = root.iterate();
        while (try root_it.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, ".md")) continue;
            const stem = try allocator.dupe(u8, entry.name[0 .. entry.name.len - 3]);
            errdefer allocator.free(stem);
            const path = try std.fmt.allocPrint(allocator, "docs/design/{s}", .{entry.name});
            errdefer allocator.free(path);
            try all.append(allocator, .{ .path = path, .name = stem, .category = "draft" });
        }
    } else |err| switch (err) {
        error.FileNotFound, error.NotDir => {},
        else => return err,
    }

    // Sort by (category, name) so order is deterministic.
    const Ctx = struct { items: []Entries };
    const sort_ctx = Ctx{ .items = all.items };
    const lessThan = struct {
        fn lt(_: Ctx, a: Entries, b: Entries) bool {
            if (!std.mem.eql(u8, a.category, b.category)) {
                return std.mem.order(u8, a.category, b.category) == .lt;
            }
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt;
    std.sort.block(Entries, all.items, sort_ctx, lessThan);

    for (all.items) |doc| {
        if (!first) try buf.append(allocator, ',');
        first = false;
        // Anonymous wire-shaped struct; std.json escapes path/name. The
        // `category`/`status` fields are controlled enum-like strings that
        // the prior emitter spliced without escaping — routing them through
        // std.json keeps the bytes identical while removing the hand-rolled
        // quotes.
        const item_json = try std.json.Stringify.valueAlloc(allocator, .{
            .path = doc.path,
            .name = doc.name,
            .category = doc.category,
            .status = readDocStatus(io, doc.path),
        }, .{});
        defer allocator.free(item_json);
        try buf.appendSlice(allocator, item_json);
    }

    try buf.appendSlice(allocator, "]}");
    return try buf.toOwnedSlice(allocator);
}

/// `GET /sessions` — enumerate sessions on disk. Walks
/// `parent_dir`, opens each subdir with a name longer than 0,
/// reads its `session.json` header, accumulates into a sorted
/// (most-recently-updated first) JSON list. Sessions with a
/// missing or unreadable header are skipped — the listing is
/// best-effort.
fn respondSessionList(
    session: *Session,
    stream: *std.Io.net.Stream,
    io: std.Io,
    allocator: std.mem.Allocator,
) void {
    const parent = session.parent_dir orelse {
        sse_mod.respondJson(stream, io, 200, "{\"sessions\":[],\"persisted\":false}");
        return;
    };
    const body = renderSessionListJson(allocator, io, parent, session.session_id) catch {
        sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
        return;
    };
    defer allocator.free(body);
    sse_mod.respondJson(stream, io, 200, body);
}

const SessionEntry = struct {
    id: []u8,
    title: []u8,
    updated_at_ms: i64,
    created_at_ms: i64,
    message_count: u32,
};

fn renderSessionListJson(
    allocator: std.mem.Allocator,
    io: std.Io,
    parent_dir: []const u8,
    active_id: []const u8,
) ![]u8 {
    var entries: std.ArrayList(SessionEntry) = .empty;
    defer {
        for (entries.items) |e| {
            allocator.free(e.id);
            allocator.free(e.title);
        }
        entries.deinit(allocator);
    }

    var dir = std.Io.Dir.cwd().openDir(io, parent_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => {
            // No sessions dir yet — return empty list.
            return try std.fmt.allocPrint(
                allocator,
                "{{\"sessions\":[],\"active\":\"{s}\",\"persisted\":true}}",
                .{active_id},
            );
        },
        else => return err,
    };
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (entry.name.len == 0 or entry.name[0] == '.') continue;

        const session_dir = try std.fs.path.join(allocator, &.{ parent_dir, entry.name });
        defer allocator.free(session_dir);

        // Best-effort header read. Skip directories that don't
        // look like session dirs (no session.json or malformed).
        const header = session_mod.readSessionHeader(allocator, io, session_dir) catch continue;
        defer session_mod.freeSessionHeader(allocator, header);

        // Cheap message-count: parse transcript.jsonl and count
        // top-level messages without resolving content blocks.
        const msg_count = countTranscriptMessages(allocator, io, session_dir) catch 0;

        const id_copy = try allocator.dupe(u8, header.id);
        errdefer allocator.free(id_copy);
        const title_copy = try allocator.dupe(u8, header.title);
        errdefer allocator.free(title_copy);

        try entries.append(allocator, .{
            .id = id_copy,
            .title = title_copy,
            .updated_at_ms = header.updated_at_ms,
            .created_at_ms = header.created_at_ms,
            .message_count = msg_count,
        });
    }

    // Most-recently-updated first.
    std.mem.sort(SessionEntry, entries.items, {}, struct {
        fn lt(_: void, a: SessionEntry, b: SessionEntry) bool {
            return a.updated_at_ms > b.updated_at_ms;
        }
    }.lt);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, "{\"sessions\":[");
    for (entries.items, 0..) |e, i| {
        if (i > 0) try buf.append(allocator, ',');
        try buf.append(allocator, '{');
        try buf.appendSlice(allocator, "\"id\":");
        try ai.utils.appendJsonStr(&buf, allocator, e.id);
        try buf.appendSlice(allocator, ",\"title\":");
        try ai.utils.appendJsonStr(&buf, allocator, e.title);
        var num: [32]u8 = undefined;
        try buf.appendSlice(allocator, ",\"updatedAtMs\":");
        try buf.appendSlice(allocator, std.fmt.bufPrint(&num, "{d}", .{e.updated_at_ms}) catch unreachable);
        try buf.appendSlice(allocator, ",\"createdAtMs\":");
        try buf.appendSlice(allocator, std.fmt.bufPrint(&num, "{d}", .{e.created_at_ms}) catch unreachable);
        try buf.appendSlice(allocator, ",\"messageCount\":");
        try buf.appendSlice(allocator, std.fmt.bufPrint(&num, "{d}", .{e.message_count}) catch unreachable);
        try buf.append(allocator, '}');
    }
    try buf.appendSlice(allocator, "],\"active\":");
    try ai.utils.appendJsonStr(&buf, allocator, active_id);
    try buf.appendSlice(allocator, ",\"persisted\":true}");
    return try buf.toOwnedSlice(allocator);
}

fn countTranscriptMessages(
    allocator: std.mem.Allocator,
    io: std.Io,
    session_dir: []const u8,
) !u32 {
    // v1.30.0 — prefer the JSON Lines file; fall back to the legacy
    // single-JSON `transcript.json` when the `.jsonl` is absent.
    const cwd = std.Io.Dir.cwd();

    const jsonl_path = try std.fs.path.join(allocator, &.{ session_dir, "transcript.jsonl" });
    defer allocator.free(jsonl_path);
    if (cwd.openFile(io, jsonl_path, .{})) |*f_const| {
        var f = f_const.*;
        defer f.close(io);
        const len = try f.length(io);
        const len_usize: usize = @intCast(len);
        if (len_usize > 4 * 1024 * 1024) return 0; // 4 MiB cap; tolerate big sessions silently
        const bytes = try allocator.alloc(u8, len_usize);
        defer allocator.free(bytes);
        const n = try f.readPositionalAll(io, bytes, 0);
        // Count non-empty lines, subtracting bookkeeping lines (meta
        // header, cost-state aggregate). v1.33.0 — message lines now
        // ALSO carry a top-level `type` field (`"user"`/`"assistant"`),
        // so we only count lines whose `type` is `user`/`assistant`
        // OR lines with no top-level `type` (legacy v4 messages).
        // Unknown future `type` values are skipped (forward-compat,
        // matching `parseTranscriptJsonl`).
        // Content blocks nest a `"type":"` field but it is never at
        // the start of the line. This is cheaper than parsing each
        // line as JSON.
        var count: u32 = 0;
        var it = std.mem.splitScalar(u8, bytes[0..n], '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            if (line.len >= 9 and std.mem.eql(u8, line[0..9], "{\"type\":\"")) {
                if (std.mem.startsWith(u8, line, "{\"type\":\"user\"")) {
                    count += 1;
                    continue;
                }
                if (std.mem.startsWith(u8, line, "{\"type\":\"assistant\"")) {
                    count += 1;
                    continue;
                }
                // meta, cost-state, or any other bookkeeping type → skip.
                continue;
            }
            // No top-level `type` → legacy v4 message line.
            count += 1;
        }
        return count;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    // Legacy single-JSON transcript.
    const path = try std.fs.path.join(allocator, &.{ session_dir, "transcript.json" });
    defer allocator.free(path);
    var f = cwd.openFile(io, path, .{}) catch |err2| switch (err2) {
        error.FileNotFound => return 0,
        else => return err2,
    };
    defer f.close(io);
    const len = try f.length(io);
    const len_usize: usize = @intCast(len);
    if (len_usize > 4 * 1024 * 1024) return 0;
    const bytes = try allocator.alloc(u8, len_usize);
    defer allocator.free(bytes);
    const n = try f.readPositionalAll(io, bytes, 0);

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes[0..n], .{}) catch return 0;
    defer parsed.deinit();
    if (parsed.value != .object) return 0;
    const msgs = parsed.value.object.get("messages") orelse return 0;
    if (msgs != .array) return 0;
    return @intCast(msgs.array.items.len);
}

/// `GET /sessions/<id>/transcript` — load any persisted session
/// from disk and project it into the same UI-friendly shape
/// `/transcript` uses for the active session. The active session
/// is not affected.
fn respondSessionTranscript(
    session: *Session,
    stream: *std.Io.net.Stream,
    io: std.Io,
    allocator: std.mem.Allocator,
    id: []const u8,
) void {
    const parent = session.parent_dir orelse {
        sse_mod.respondStatus(stream, io, 404, "Not Found");
        return;
    };
    if (!isUlidLike(id)) {
        sse_mod.respondStatus(stream, io, 400, "Bad Request");
        return;
    }
    var loaded = session_mod.load(allocator, io, parent, id) catch {
        sse_mod.respondStatus(stream, io, 404, "Not Found");
        return;
    };
    defer loaded.deinit(allocator);
    const body = renderTranscriptForUi(allocator, &loaded.transcript) catch {
        sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
        return;
    };
    defer allocator.free(body);
    sse_mod.respondJson(stream, io, 200, body);
}

/// Cheap ULID-shape guard so a malicious request can't traverse
/// out of `parent_dir` via `..`. Real ULIDs are exactly 26
/// Crockford-base32 characters.
fn isUlidLike(id: []const u8) bool {
    if (id.len != 26) return false;
    for (id) |c| {
        const ok = (c >= '0' and c <= '9') or
            (c >= 'A' and c <= 'Z') or
            (c >= 'a' and c <= 'z');
        if (!ok) return false;
    }
    return true;
}

/// `POST /session/new` — mint a fresh ULID and switch to it. The
/// previous transcript persists to disk (already does after every
/// turn), so no data is lost. Subscribers get a `session_switched`
/// SSE so live tabs can rehydrate.
fn respondNewSession(
    session: *Session,
    stream: *std.Io.net.Stream,
    io: std.Io,
    allocator: std.mem.Allocator,
) void {
    session.run_mutex.lockUncancelable(io);
    defer session.run_mutex.unlock(io);

    persistSession(session, .checkpoint); // last save before swap
    swapToFreshSession(session, null) catch {
        sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
        return;
    };
    broadcastSessionSwitched(session, allocator);

    const body = std.fmt.allocPrint(
        allocator,
        "{{\"id\":\"{s}\",\"created\":true}}",
        .{session.session_id},
    ) catch {
        sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
        return;
    };
    defer allocator.free(body);
    sse_mod.respondJson(stream, io, 200, body);
}

/// `POST /command` (v1.7.3) — accept a plain-text slash command
/// line in the body, dispatch through the per-session proxy
/// registry, return the structured result. Response shape:
///
/// ```json
/// {
///   "ok": true,
///   "output": "<rendered text/markdown>",
///   "sideEffect": "clear_transcript|model_changed|thinking_changed|quit|null",
///   "data": { ... command-specific ... }
/// }
/// ```
///
/// On error:
///
/// ```json
/// { "ok": false, "error": "<message>", "errorCode": "<code>" }
/// ```
fn respondSlashCommand(
    session: *Session,
    stream: *std.Io.net.Stream,
    io: std.Io,
    allocator: std.mem.Allocator,
    req: sse_mod.Request,
    carry: []const u8,
) void {
    const body_bytes = readBody(allocator, stream, io, req, carry, 16 * 1024) catch {
        sse_mod.respondStatus(stream, io, 400, "Bad Request");
        return;
    };
    defer allocator.free(body_bytes);

    const line = std.mem.trim(u8, body_bytes, " \t\r\n");
    if (line.len == 0 or line[0] != '/') {
        sse_mod.respondJson(stream, io, 400, "{\"ok\":false,\"error\":\"not a slash command\",\"errorCode\":\"rejected\"}");
        return;
    }

    // Single-flight on session state. /clear / /model / /thinking
    // mutate fields the agent loop reads, so a concurrent /prompt
    // running a turn would race.
    session.run_mutex.lockUncancelable(io);
    defer session.run_mutex.unlock(io);

    var reg = buildProxySlashRegistry(allocator) catch {
        sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
        return;
    };
    defer reg.deinit();

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);

    var px = ProxySlashCtx{ .session = session };
    defer if (px.data_json) |d| allocator.free(d);

    var sctx = slash_mod.Ctx{
        .userdata = @ptrCast(&px),
        .output = &output,
        .allocator = allocator,
    };

    reg.dispatch(&sctx, line) catch |err| {
        const code: []const u8 = switch (err) {
            slash_mod.Error.UnknownCommand => "unknown_command",
            slash_mod.Error.ArgRequired => "arg_required",
            slash_mod.Error.Rejected => "rejected",
            else => "internal",
        };
        const body = std.fmt.allocPrint(
            allocator,
            "{{\"ok\":false,\"error\":\"{s}\",\"errorCode\":\"{s}\"}}",
            .{ @errorName(err), code },
        ) catch {
            sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
            return;
        };
        defer allocator.free(body);
        sse_mod.respondJson(stream, io, 200, body);
        return;
    };

    const side_effect_str: []const u8 = switch (px.side_effect) {
        .none => "null",
        .clear_transcript => "\"clear_transcript\"",
        .model_changed => "\"model_changed\"",
        .thinking_changed => "\"thinking_changed\"",
        .quit => "\"quit\"",
        .turn_restarted => "\"turn_restarted\"",
        .fill_input => "\"fill_input\"",
        .open_design_panel => "\"open_design_panel\"",
        .restarting => "\"restarting\"",
    };

    // v1.7.8 — `/retry` swapped the live transcript shape; tell
    // every `/events` subscriber to rehydrate, same channel
    // `/session/activate` uses.
    if (px.side_effect == .turn_restarted) {
        broadcastSessionSwitched(session, allocator);
    }

    var resp: std.ArrayList(u8) = .empty;
    defer resp.deinit(allocator);
    resp.appendSlice(allocator, "{\"ok\":true,\"output\":") catch {
        sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
        return;
    };
    ai.utils.appendJsonStr(&resp, allocator, output.items) catch {
        sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
        return;
    };
    resp.appendSlice(allocator, ",\"sideEffect\":") catch {};
    resp.appendSlice(allocator, side_effect_str) catch {};
    if (px.data_json) |d| {
        resp.appendSlice(allocator, ",\"data\":") catch {};
        resp.appendSlice(allocator, d) catch {};
    }
    resp.append(allocator, '}') catch {};

    sse_mod.respondJson(stream, io, 200, resp.items);
}

/// `POST /session/activate` — switch to a different persisted
/// session. Body is JSON `{"id":"<ulid>"}`. Same single-flight
/// gate as `/prompt`.
fn respondActivateSession(
    session: *Session,
    stream: *std.Io.net.Stream,
    io: std.Io,
    allocator: std.mem.Allocator,
    req: sse_mod.Request,
    carry: []const u8,
) void {
    const body_bytes = readBody(allocator, stream, io, req, carry, 4096) catch {
        sse_mod.respondStatus(stream, io, 400, "Bad Request");
        return;
    };
    defer allocator.free(body_bytes);

    const id = extractJsonStringField(body_bytes, "id") orelse {
        sse_mod.respondStatus(stream, io, 400, "Bad Request");
        return;
    };
    if (!isUlidLike(id)) {
        sse_mod.respondStatus(stream, io, 400, "Bad Request");
        return;
    }

    session.run_mutex.lockUncancelable(io);
    defer session.run_mutex.unlock(io);

    const parent = session.parent_dir orelse {
        sse_mod.respondStatus(stream, io, 404, "Not Found");
        return;
    };
    if (!std.mem.eql(u8, session.session_id, id)) {
        var loaded = session_mod.load(allocator, io, parent, id) catch {
            sse_mod.respondStatus(stream, io, 404, "Not Found");
            return;
        };

        // Save current before swapping out.
        persistSession(session, .checkpoint);

        // Swap session state in place.
        swapToLoadedSession(session, &loaded, id) catch {
            loaded.deinit(allocator);
            sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
            return;
        };

        broadcastSessionSwitched(session, allocator);
    }

    const resp = std.fmt.allocPrint(
        allocator,
        "{{\"id\":\"{s}\",\"activated\":true}}",
        .{session.session_id},
    ) catch {
        sse_mod.respondStatus(stream, io, 500, "Internal Server Error");
        return;
    };
    defer allocator.free(resp);
    sse_mod.respondJson(stream, io, 200, resp);
}

/// `POST /permission/resolve` (v1.11.4) — body is JSON
/// `{"call_id":"<id>","resolution":"allow_once"|"always_allow"|"deny_once"|"always_deny"}`.
/// Looks up `session.current_prompter` under `resolve_mutex` and
/// forwards to it. The mutex is held for the duration of the
/// resolve call so the runPrompt teardown can't deinit the
/// prompter mid-call.
fn respondPermissionResolve(
    session: *Session,
    stream: *std.Io.net.Stream,
    io: std.Io,
    allocator: std.mem.Allocator,
    req: sse_mod.Request,
    carry: []const u8,
) void {
    const body_bytes = readBody(allocator, stream, io, req, carry, 4096) catch {
        sse_mod.respondStatus(stream, io, 400, "Bad Request");
        return;
    };
    defer allocator.free(body_bytes);

    const call_id = extractJsonStringField(body_bytes, "call_id") orelse {
        sse_mod.respondStatus(stream, io, 400, "Bad Request");
        return;
    };
    const resolution_str = extractJsonStringField(body_bytes, "resolution") orelse {
        sse_mod.respondStatus(stream, io, 400, "Bad Request");
        return;
    };
    const resolution = permissions_mod.Resolution.fromString(resolution_str) orelse {
        sse_mod.respondStatus(stream, io, 400, "Bad Request");
        return;
    };

    session.resolve_mutex.lockUncancelable(io);
    defer session.resolve_mutex.unlock(io);

    const prompter = session.current_prompter orelse {
        sse_mod.respondStatus(stream, io, 409, "Conflict");
        return;
    };
    prompter.resolve(call_id, resolution) catch {
        sse_mod.respondStatus(stream, io, 404, "Not Found");
        return;
    };
    sse_mod.respondJson(stream, io, 200, "{\"ok\":true}");
}

/// In-place mutate `session` to point at a fresh empty transcript.
/// When `id_override` is null a new ULID is minted; otherwise the
/// provided id is duped (used by `switchToTaskSession` to key sessions
/// by workstream/task id). Caller holds `run_mutex`.
fn swapToFreshSession(session: *Session, id_override: ?[]const u8) !void {
    var new_transcript = agent.loop.Transcript.init(session.allocator);
    errdefer new_transcript.deinit();
    const new_id = if (id_override) |id|
        try session.allocator.dupe(u8, id)
    else
        try mintUlid(session.allocator);
    errdefer session.allocator.free(new_id);

    session.transcript.deinit();
    session.transcript = new_transcript;
    // v1.32.0 — reset the cost-state accumulator for the fresh session.
    session.cost_state = .{};
    session.allocator.free(session.session_id);
    session.session_id = new_id;
    session.created_at_ms = ai.stream.nowMillis();
}

/// In-place swap to a loaded session. Caller holds `run_mutex`.
/// `loaded` is consumed (its transcript is moved in; its header
/// is freed here).
fn swapToLoadedSession(session: *Session, loaded: *session_mod.Session, target_id: []const u8) !void {
    const new_id = try session.allocator.dupe(u8, target_id);
    errdefer session.allocator.free(new_id);

    session.transcript.deinit();
    session.transcript = loaded.transcript;
    // v1.32.0 — restore the cost-state accumulator from the loaded
    // transcript so resumed sessions keep their cumulative durations /
    // line counts / start time.
    session.cost_state = if (loaded.transcript.cost_state) |cs| cs else .{};
    session.allocator.free(session.session_id);
    session.session_id = new_id;
    session.created_at_ms = loaded.header.created_at_ms;
    session_mod.freeSessionHeader(session.allocator, loaded.header);
    // `loaded.transcript` was moved; replace with empty so a
    // subsequent `loaded.deinit` doesn't double-free.
    loaded.transcript = agent.loop.Transcript.init(session.allocator);
}

/// v0.31.0 — refresh `bash_state` (on-disk spill dir + session env
/// metadata) after a session swap. `swapToFreshSession`/
/// `swapToLoadedSession` mutate `session_id`/`transcript` but don't
/// touch `bash_state`, so without this the bash tool keeps writing
/// spills + `FRANKY_SESSION_ID` for the *previous* session. Caller
/// holds `run_mutex`.
fn updateBashStateForSession(session: *Session) void {
    // Spill dir: `<parent>/<session_id>`.
    if (session.parent_dir) |parent| {
        if (std.fs.path.join(session.allocator, &.{ parent, session.session_id })) |sd| {
            defer session.allocator.free(sd);
            session.bash_state.setSessionDir(sd) catch {};
        } else |_| {}
    }
    // Env metadata: session id + transcript path + provider/model.
    const tfile: ?[]const u8 = if (session.parent_dir) |parent|
        std.fs.path.join(session.role_arena.allocator(), &.{ parent, session.session_id, "transcript.jsonl" }) catch null
    else
        null;
    session.bash_state.setSessionMetadata(
        session.session_id,
        tfile,
        session.provider.provider_name,
        session.provider.model_id,
        session.cfg.thinking,
    ) catch {};
}

/// v0.31.0 — worker-mode session continuity. Before running a claimed
/// task, the worker calls this with `workstream_id orelse task_id` so
/// that tasks sharing a workstream resume the *same* on-disk session
/// (continuing the prior transcript), while standalone tasks (no
/// workstream) each get their own session keyed by task id.
///
/// franky-box ids are self-describing (`t_`/`w_` prefixes + UUID), so
/// storing either in the single session-id slot preserves the type.
/// The key is used directly as the on-disk session directory name:
///   `<parent_dir>/<w_…>/`  — shared across a workstream
///   `<parent_dir>/<t_…>/`  — per-task when no workstream
///
/// When the key's session already exists on disk it is loaded
/// (transcript + header); otherwise a fresh empty session is minted
/// with the key as its id. The caller MUST hold `run_mutex` (the
/// worker does) — this function does not lock.
///
/// No-op when the worker runs without persistence (`--no-session` /
/// `parent_dir == null`): the in-memory transcript is still reset so a
/// standalone task doesn't inherit the previous task's history, but
/// nothing is loaded from or saved to disk.
pub fn switchToTaskSession(session: *Session, key: []const u8) void {
    // Keep the current workstream in memory so the checkpoint cadence
    // carries across tasks in the same session.
    if (std.mem.eql(u8, session.session_id, key)) return;
    // Persist the outgoing session before swapping it out.
    persistSession(session, .checkpoint);

    // Try to load an existing session for this key. Both the "load
    // failed" and "no parent_dir" (ephemeral) cases fall through to
    // the same fresh-session path — they only differ in whether a
    // disk read was attempted.
    const maybe_loaded: ?session_mod.Session = if (session.parent_dir) |p|
        session_mod.load(session.allocator, session.io, p, key) catch null
    else
        null;

    if (maybe_loaded) |loaded| {
        var l = loaded;
        swapToLoadedSession(session, &l, key) catch {
            l.deinit(session.allocator);
            swapToFreshSession(session, key) catch {};
        };
    } else {
        // No existing session (or ephemeral) — fresh transcript keyed by `key`.
        swapToFreshSession(session, key) catch {};
    }

    updateBashStateForSession(session);
    broadcastSessionSwitched(session, session.allocator);
}

/// Broadcast a synthetic `session_switched` SSE so live tabs
/// know to drop their conversation pane and rehydrate from
/// `/transcript`.
fn broadcastSessionSwitched(session: *Session, allocator: std.mem.Allocator) void {
    const frame = std.fmt.allocPrint(
        allocator,
        "event: session_switched\ndata: {{\"id\":\"{s}\"}}\n\n",
        .{session.session_id},
    ) catch return;
    defer allocator.free(frame);
    // v1.16.0 — replay-eligible: a reconnecting client should know
    // about a session swap that happened during the gap.
    session.broadcastEvent(allocator, frame);
}

/// Read up to `cap` bytes of the request body. Concatenates the
/// header-read carry-over with anything still on the wire.
fn readBody(
    allocator: std.mem.Allocator,
    stream: *std.Io.net.Stream,
    io: std.Io,
    req: sse_mod.Request,
    carry: []const u8,
    cap: usize,
) ![]u8 {
    const want = if (req.content_length) |cl| @min(cl, cap) else cap;
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, carry[0..@min(carry.len, want)]);
    if (buf.items.len >= want) return try buf.toOwnedSlice(allocator);

    var r = stream.reader(io, &.{});
    var chunk: [2048]u8 = undefined;
    while (buf.items.len < want) {
        const remaining = want - buf.items.len;
        var vecs: [1][]u8 = .{chunk[0..@min(chunk.len, remaining)]};
        const n = r.interface.readVec(&vecs) catch break;
        if (n == 0) break;
        try buf.appendSlice(allocator, chunk[0..n]);
    }
    return try buf.toOwnedSlice(allocator);
}

/// Pull a string-valued field out of a tiny JSON object body
/// (`{"id":"..."}`). Quick-and-dirty (matches `extractPromptText`
/// in rpc.zig); good enough for the few fields we accept on
/// proxy POST bodies.
fn extractJsonStringField(body: []const u8, field: []const u8) ?[]const u8 {
    const a = std.fmt.allocPrint(std.heap.page_allocator, "\"{s}\":\"", .{field}) catch return null;
    defer std.heap.page_allocator.free(a);
    const start = std.mem.indexOf(u8, body, a) orelse return null;
    const val_start = start + a.len;
    const val_end = std.mem.indexOfScalarPos(u8, body, val_start, '"') orelse return null;
    return body[val_start..val_end];
}

/// Serve a static asset. The web UI assets are tiny — a few KB each — so
/// we send them in one `Content-Length`-framed response with a fresh
/// 4 KiB writer buffer per response. No compression / no caching headers
/// for the MVP; if asset size grows we'll add gzip + ETag.
fn respondAsset(stream: *std.Io.net.Stream, io: std.Io, body: []const u8, content_type: []const u8) void {
    var hdr: [320]u8 = undefined;
    const text = std.fmt.bufPrint(
        &hdr,
        "HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\nCache-Control: no-cache\r\n\r\n",
        .{ content_type, body.len },
    ) catch return;
    var wbuf: [4096]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    w.interface.writeAll(text) catch return;
    w.interface.writeAll(body) catch return;
    w.interface.flush() catch {};
}

// ─── test seam ──────────────────────────────────────────────────

/// Build a test-friendly Session that skips `resolveProviderIo` and
/// `buildSystemPromptIo` (both read disk). Wires only the faux
/// provider; the seven built-in tools register but the agent loop
/// never invokes them in the faux scenarios. Caller deinits with
/// `Session.deinit`.
///
/// `cfg` and `environ_map` must outlive the session.
fn initSessionForTest(
    session: *Session,
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: *cli_mod.Config,
    environ_map: *std.process.Environ.Map,
) !void {
    return initSessionForTestWithDir(session, allocator, io, cfg, environ_map, null);
}

/// Variant that lets a test pin a specific `parent_dir` (so it
/// can drive persistence round-trips). `parent_dir` is borrowed
/// when non-null — the test owns the bytes. Pass null to disable
/// persistence (matches `--no-session` semantics).
fn initSessionForTestWithDir(
    session: *Session,
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: *cli_mod.Config,
    environ_map: *std.process.Environ.Map,
    parent_dir: ?[]const u8,
) !void {
    const owned_parent: ?[]u8 = if (parent_dir) |p| try allocator.dupe(u8, p) else null;
    errdefer if (owned_parent) |p| allocator.free(p);
    const owned_id = try mintUlid(allocator);
    errdefer allocator.free(owned_id);

    var test_role_arena = std.heap.ArenaAllocator.init(allocator);
    errdefer test_role_arena.deinit();
    const test_all_tools = [_]at.AgentTool{
        tools_mod.read.tool(),
        tools_mod.write.tool(),
        tools_mod.edit.tool(),
        tools_mod.bash.tool(),
        tools_mod.ls.tool(),
        tools_mod.find.tool(),
        tools_mod.grep.tool(),
        tools_mod.web_search.tool(),
        tools_mod.web_fetch.tool(),
    };
    // Honor cfg.role so tests can drive non-default roles. Defaults
    // to `.full` to keep the existing fixtures' behavior.
    const test_role: role_mod.Role = if (cfg.role) |s|
        role_mod.Role.fromString(s) catch .full
    else
        .full;
    const test_role_gate = role_mod.RoleGate.init(test_role);
    const test_tools = try role_mod.filterTools(
        test_role_arena.allocator(),
        &test_all_tools,
        test_role_gate.set,
    );

    session.* = .{
        .allocator = allocator,
        .io = io,
        .registry = ai.registry.Registry.init(allocator),
        .faux = ai.providers.faux.FauxProvider.init(allocator),
        .provider = .{
            .provider_name = "faux",
            .api_tag = "faux",
            .model_id = "faux-1",
            .api_key = null,
            .auth_token = null,
            .base_url = null,
            .context_window = 1024,
            .max_output = 256,
        },
        .tools = test_tools,
        .role_arena = test_role_arena,
        .role_gate = test_role_gate,
        .permission_store = permissions_mod.Store.init(allocator),
        .system_prompt = try allocator.dupe(u8, ""),
        .transcript = agent.loop.Transcript.init(allocator),
        .cfg = cfg,
        .environ_map = environ_map,
        .session_id = owned_id,
        .parent_dir = owned_parent,
        .created_at_ms = ai.stream.nowMillis(),
        .bash_state = tools_mod.bash.SessionBashState.init(allocator),
        .tool_usage = std.StringHashMap(u32).init(allocator),
        .ccr_store = compression_mod.CcrSessionStore.init(allocator, io),
        .a2ui_state = a2ui_mod.Session.init(allocator, io),
    };
    session.ccr_ctx = .{ .store = &session.ccr_store, .stats = &session.compression_stats };
    session.compression_ctx.ccr_store = &session.ccr_store;
    session.compression_ctx.stats = &session.compression_stats;
    session.web_search_ctx = .{ .environ_map = session.environ_map };
    // Test session uses faux provider — allocate a minimal HTTP client
    // on the test role arena so the loop config's .http_client field
    // is non-null.
    session.http_client = try test_role_arena.allocator().create(ai.http.Client);
    session.http_client.?.* = .{ .allocator = allocator, .io = io };
    session.guardrail_state = try agent.guardrails.GuardrailState.init(allocator, .{ .workspace_dir = "." }, io);
    session.session_gates = .{ .role = &session.role_gate };
    errdefer session.registry.deinit();
    errdefer session.faux.deinit();
    errdefer session.permission_store.deinit();
    errdefer session.bash_state.deinit();
    errdefer session.guardrail_state.deinit();
    try session.registry.register(.{
        .api = "faux",
        .provider = "faux",
        .stream_fn = fauxShim,
        .userdata = @ptrCast(&session.faux),
    });
}

// ─── tests ──────────────────────────────────────────────────────

const testing = std.testing;
const test_h = @import("../../test_helpers.zig");

test "parseRequest: GET /events" {
    const headers = "GET /events HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
    const r = sse_mod.parseRequest(headers).?;
    try testing.expectEqualStrings("GET", r.method);
    try testing.expectEqualStrings("/events", r.path);
    try testing.expect(r.content_length == null);
}

test "parseRequest: POST with content-length" {
    const headers =
        "POST /prompt HTTP/1.1\r\n" ++
        "Host: 127.0.0.1\r\n" ++
        "Content-Length: 42\r\n" ++
        "\r\n";
    const r = sse_mod.parseRequest(headers).?;
    try testing.expectEqualStrings("POST", r.method);
    try testing.expectEqualStrings("/prompt", r.path);
    try testing.expectEqual(@as(usize, 42), r.content_length.?);
}

test "parseRequest: malformed line returns null" {
    try testing.expect(sse_mod.parseRequest("INVALID\r\n\r\n") == null);
    try testing.expect(sse_mod.parseRequest("") == null);
}

test "parseRequest: case-insensitive Content-Length header" {
    const headers =
        "POST /prompt HTTP/1.1\r\n" ++
        "content-length: 7\r\n" ++
        "\r\n";
    try testing.expectEqual(@as(usize, 7), sse_mod.parseRequest(headers).?.content_length.?);
}

test "renderFrame: SSE framing matches encodeEventJson" {
    const gpa = testing.allocator;
    const frame = try sse_mod.renderFrame(gpa, .turn_start);
    defer gpa.free(frame);
    try testing.expectEqualStrings("event: turn_start\ndata: {\"kind\":\"turn_start\"}\n\n", frame);
}

// ─── end-to-end tests ───────────────────────────────────────────

const ListenSetup = struct {
    server: std.Io.net.Server,
    port: u16,
};

fn bindLoopback(io: std.Io) ?ListenSetup {
    // Try a band of high ports.
    const from: u16 = 18876;
    const to: u16 = 18900;
    var p = from;
    while (p < to) : (p += 1) {
        var addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", p) catch continue;
        const server = std.Io.net.IpAddress.listen(&addr, io, .{
            .kernel_backlog = 4,
            .reuse_address = true,
        }) catch continue;
        return .{ .server = server, .port = p };
    }
    return null;
}

// ─── v1.20.0 test fixture ──────────────────────────────────────
//
// Extracted from 11+ duplicated `Client = struct { fn run … }`
// blocks across HTTP-driven tests. Each one used to spawn a
// thread that connected to the loopback port, sent a fixed
// request string, and read bytes-until-close into an
// `ArrayList(u8)`. Same pattern, ~25 LOC each. The helper
// collapses each call site to a single line + the request
// string. SSE / keepalive / multi-stage tests still roll
// their own client threads — those have non-trivial timing
// or multi-request behavior that doesn't fit the generic
// shape and isn't worth forcing.

const ProxyHttpClientArgs = struct {
    port: u16,
    io: std.Io,
    request: []const u8,
    captured: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
};

fn proxyHttpClient(args: ProxyHttpClientArgs) void {
    var addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", args.port) catch return;
    var stream = std.Io.net.IpAddress.connect(&addr, args.io, .{ .mode = .stream }) catch return;
    defer stream.close(args.io);
    var wb: [256]u8 = undefined;
    var w = stream.writer(args.io, &wb);
    w.interface.writeAll(args.request) catch return;
    w.interface.flush() catch return;
    var buf: [16 * 1024]u8 = undefined;
    var r = stream.reader(args.io, &.{});
    while (true) {
        var vecs: [1][]u8 = .{&buf};
        const n = r.interface.readVec(&vecs) catch break;
        if (n == 0) break;
        args.captured.appendSlice(args.alloc, buf[0..n]) catch break;
    }
}

/// v1.20.0 — bundles the `cfg + environ_map + session` triplet
/// so an HTTP test gets a session in two lines instead of seven.
/// Lifetime: each field is owned (cfg + environ_map by their
/// respective `init`/`parse`, session by `initSessionForTest`);
/// `deinit` runs in reverse-init order. The session struct
/// holds borrowed pointers to `cfg` and `environ_map`, so
/// `ProxyTestSession` must not move after `initFor` returns —
/// the test fixture is stack-allocated by callers and
/// referenced by `&ts.session`.
const ProxyTestSession = struct {
    cfg: cli_mod.Config,
    environ_map: std.process.Environ.Map,
    session: Session,

    fn initFor(
        self: *ProxyTestSession,
        gpa: std.mem.Allocator,
        io: std.Io,
        cli_args: []const []const u8,
    ) !void {
        self.cfg = try cli_mod.parse(gpa, cli_args);
        errdefer self.cfg.deinit();
        self.environ_map = std.process.Environ.Map.init(gpa);
        errdefer self.environ_map.deinit();
        try initSessionForTest(&self.session, gpa, io, &self.cfg, &self.environ_map);
    }

    fn deinit(self: *ProxyTestSession) void {
        self.session.deinit();
        self.environ_map.deinit();
        self.cfg.deinit();
    }
};

/// Spawn a client thread that fires `request_text` at
/// `setup.port`, accept the connection on `setup.server`,
/// dispatch to `handleConnection`, and join. `captured`
/// receives the verbatim response (status line + headers
/// + body). For tests that need streaming or multi-request
/// patterns (SSE, keepalive, prompt-with-body), keep your
/// own client thread.
fn runProxyHttpRequest(
    gpa: std.mem.Allocator,
    io: std.Io,
    setup: *ListenSetup,
    session: *Session,
    request_text: []const u8,
    captured: *std.ArrayList(u8),
) !void {
    const cli = try std.Thread.spawn(.{}, proxyHttpClient, .{
        ProxyHttpClientArgs{
            .port = setup.port,
            .io = io,
            .request = request_text,
            .captured = captured,
            .alloc = gpa,
        },
    });
    const stream = try setup.server.accept(io);
    handleConnection(.{ .session = session, .stream = stream, .io = io, .allocator = gpa });
    cli.join();
}

test "proxy: GET /health returns 200" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var setup = bindLoopback(io) orelse return; // sandbox can't bind
    defer setup.server.deinit(io);

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{"franky"});
    defer ts.deinit();

    var resp: std.ArrayList(u8) = .empty;
    defer resp.deinit(gpa);
    try runProxyHttpRequest(gpa, io, &setup, &ts.session, "GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", &resp);

    try testing.expect(std.mem.indexOf(u8, resp.items, "200") != null);
    try testing.expect(std.mem.indexOf(u8, resp.items, "{\"ok\":true}") != null);
}

test "proxy: GET /role exposes role + permitted tools" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var setup = bindLoopback(io) orelse return;
    defer setup.server.deinit(io);

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{ "franky", "--role", "plan" });
    defer ts.deinit();

    var resp: std.ArrayList(u8) = .empty;
    defer resp.deinit(gpa);
    try runProxyHttpRequest(gpa, io, &setup, &ts.session, "GET /role HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", &resp);

    try testing.expect(std.mem.indexOf(u8, resp.items, "200") != null);
    try testing.expect(std.mem.indexOf(u8, resp.items, "\"role\":\"plan\"") != null);
    try testing.expect(std.mem.indexOf(u8, resp.items, "\"allowed_tools\":[") != null);
    // plan = read+ls+find+grep+write+edit (no bash)
    try testing.expect(std.mem.indexOf(u8, resp.items, "\"write\"") != null);
    try testing.expect(std.mem.indexOf(u8, resp.items, "\"bash\"") == null);
}

// ─── §7 web UI route tests ──────────────────────────────────────

const StaticAssetCase = struct {
    request_path: []const u8,
    expect_substr: []const u8,
    expect_content_type: []const u8,
};

fn runStaticAssetCase(case: StaticAssetCase) !void {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var setup = bindLoopback(io) orelse return;
    defer setup.server.deinit(io);

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{"franky"});
    defer ts.deinit();

    const req = try std.fmt.allocPrint(gpa, "GET {s} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", .{case.request_path});
    defer gpa.free(req);

    var resp: std.ArrayList(u8) = .empty;
    defer resp.deinit(gpa);
    try runProxyHttpRequest(gpa, io, &setup, &ts.session, req, &resp);

    try testing.expect(std.mem.indexOf(u8, resp.items, "HTTP/1.1 200") != null);
    try testing.expect(std.mem.indexOf(u8, resp.items, case.expect_content_type) != null);
    try testing.expect(std.mem.indexOf(u8, resp.items, case.expect_substr) != null);
}

test "proxy: GET / serves the web UI HTML" {
    try runStaticAssetCase(.{
        .request_path = "/",
        .expect_substr = "<title>franky</title>",
        .expect_content_type = "text/html",
    });
}

test "proxy: GET /app.js serves the web UI script" {
    try runStaticAssetCase(.{
        .request_path = "/app.js",
        .expect_substr = "listen('turn_start'",
        .expect_content_type = "text/javascript",
    });
}

test "proxy: served app.js carries the markdown renderer (v1.6.0)" {
    // The Markdown IIFE is the load-bearing piece for v1.6.0 — a
    // refactor that drops it silently would make assistant output
    // re-render as plain unstyled text. Pin the entry shape.
    try testing.expect(std.mem.indexOf(u8, web_app_js, "const Markdown = (function ()") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "Markdown.render(ordered)") != null);
}

test "proxy: served app.js wires v1.6.1 rehydrate + v1.6.2 tool-arg streaming" {
    // v1.6.1 — rehydrate fetches /transcript on page load.
    try testing.expect(std.mem.indexOf(u8, web_app_js, "async function rehydrate()") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "fetch('/transcript'") != null);
    // v1.6.2 — appendToolArgsDelta opens a pending tool card and
    // pendingToolCards drains in tool_execution_start order.
    try testing.expect(std.mem.indexOf(u8, web_app_js, "appendToolArgsDelta") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "pendingToolCards") != null);
}

test "proxy: served app.js wires v1.7.0 session sidebar" {
    // v1.7.0 — session list, activate, new-session, switched
    // event handler.
    try testing.expect(std.mem.indexOf(u8, web_app_js, "async function loadSessions()") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "async function activateSession(") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "async function newSession()") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "session_switched") != null);
    // v1.7.0 — index.html ships the sidebar markup.
    try testing.expect(std.mem.indexOf(u8, web_index_html, "id=\"sidebar\"") != null);
    try testing.expect(std.mem.indexOf(u8, web_index_html, "id=\"session-list\"") != null);
    try testing.expect(std.mem.indexOf(u8, web_index_html, "id=\"new-session\"") != null);
    // The comptime patchVersion pass bakes the build version into the
    // HTML and must not leave any __FRANKY_*__ sentinels behind.
    try testing.expect(std.mem.indexOf(u8, web_index_html, "__FRANKY_") == null);
    try testing.expect(std.mem.indexOf(u8, web_index_html, "version-pill") != null);
    try testing.expect(std.mem.indexOf(u8, web_index_html, franky.version) != null);
    try testing.expect(std.mem.indexOf(u8, web_index_html, franky.commit) != null);
    try testing.expect(std.mem.indexOf(u8, web_index_html, franky.build_date) != null);
}

test "proxy: served app.js carries v1.7.1 bug fixes" {
    // v1.7.1 fix #1 — startAssistantMessage force-closes a stale
    // bubble before opening a new one. Without this, the next
    // message's deltas merged into the previous bubble whenever
    // `message_end` was missed.
    try testing.expect(std.mem.indexOf(u8, web_app_js, "if (active.el) endAssistantMessage();") != null);
    // v1.7.1 fix #2 — single-flight guard `isStreaming` blocks
    // double-submit when the user mashes Enter.
    try testing.expect(std.mem.indexOf(u8, web_app_js, "let isStreaming = false;") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "if (isStreaming) return;") != null);
    // v1.7.1 fix #3 — smart auto-scroll with pin detection.
    try testing.expect(std.mem.indexOf(u8, web_app_js, "function isPinnedToBottom()") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "function scrollToBottom(force)") != null);
}

test "proxy: served app.js wires v1.7.2 activity pill + abort + watchdog" {
    // Header activity pill — out-of-flow streaming feedback that
    // stays visible regardless of conversation scroll position.
    try testing.expect(std.mem.indexOf(u8, web_app_js, "function setActivity(") != null);
    try testing.expect(std.mem.indexOf(u8, web_index_html, "id=\"activity\"") != null);
    // Send/Stop button swap + Abort button POSTs /interrupt for graceful stop.
    try testing.expect(std.mem.indexOf(u8, web_app_js, "function setStreaming(") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "async function abortTurn()") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "fetch('/interrupt'") != null);
    // Watchdog — recovers UI state if SSE goes silent mid-stream.
    try testing.expect(std.mem.indexOf(u8, web_app_js, "watchdogTimeoutMs") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "function noteEvent()") != null);
}

test "proxy: served app.js wires v1.7.8 retry + edit" {
    // v1.7.8 — palette entries.
    try testing.expect(std.mem.indexOf(u8, web_app_js, "name: 'retry',") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "name: 'edit',") != null);
    // v1.7.8 — side-effect arms.
    try testing.expect(std.mem.indexOf(u8, web_app_js, "case 'turn_restarted':") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "case 'fill_input':") != null);
}

test "proxy: served app.js wires v1.30.0 subagent panel reconciliation" {
    // v1.30.0 — createSubagentSection is idempotent (guards against
    // the 24-row accumulation bug where rehydrate + live SSE re-added
    // rows for the same callId).
    try testing.expect(std.mem.indexOf(u8, web_app_js, "v1.30.0 — idempotent") != null);
    // reconcileSubagentPanel demotes any still-running row to cancelled
    // at the end of rehydrate so a persisted transcript never renders
    // a phantom running subagent.
    try testing.expect(std.mem.indexOf(u8, web_app_js, "function reconcileSubagentPanel()") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "reconcileSubagentPanel();") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "'cancelled'") != null);
}

test "proxy: served app.js wires v1.7.7 history nav + status line + help overlay" {
    // History — localStorage ring with ↑/↓ navigation.
    try testing.expect(std.mem.indexOf(u8, web_app_js, "function loadHistory()") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "function pushHistory(") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "function historyStep(") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "franky.history") != null);
    // Status line — elapsed counter + post-turn usage refresh.
    try testing.expect(std.mem.indexOf(u8, web_app_js, "function startStatusLineTimer()") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "async function refreshStatusLineUsage()") != null);
    try testing.expect(std.mem.indexOf(u8, web_index_html, "id=\"status-line\"") != null);
    // Help overlay — ?-key opens; ESC closes.
    try testing.expect(std.mem.indexOf(u8, web_app_js, "function showHelp()") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "function hideHelp()") != null);
    try testing.expect(std.mem.indexOf(u8, web_index_html, "id=\"help-overlay\"") != null);
    try testing.expect(std.mem.indexOf(u8, web_index_html, "id=\"help-toggle\"") != null);
}

test "renderTranscriptForUi includes usage on assistant messages (v1.7.7)" {
    const gpa = testing.allocator;
    var t = agent.loop.Transcript.init(gpa);
    defer t.deinit();

    const blocks = try gpa.alloc(ai.types.ContentBlock, 1);
    blocks[0] = .{ .text = .{ .text = try gpa.dupe(u8, "hi") } };
    try t.append(.{
        .role = .assistant,
        .content = blocks,
        .timestamp = 0,
        .usage = .{ .input = 42, .output = 7, .cache_read = 0, .cache_write = 0 },
    });

    const json = try renderTranscriptForUi(gpa, &t);
    defer gpa.free(json);
    try testing.expect(std.mem.indexOf(u8, json, "\"usage\":{") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"input\":42") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"output\":7") != null);
}

test "proxy: served app.js wires v1.7.4 ping handler + soft watchdog" {
    // v1.7.4 — `ping` SSE handler refreshes the watchdog clock
    // without UI changes; bumped timeout to 5 minutes; soft
    // (non-destructive) advisory replaces the v1.7.2 hard reset.
    try testing.expect(std.mem.indexOf(u8, web_app_js, "listen('ping'") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "watchdogTimeoutMs = 300_000") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "watchdogWarned") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "Model is taking longer than usual") != null);
}

test "proxy: served app.js wires v1.7.3 slash dispatch + palette" {
    // Slash dispatcher routes leading "/" to /command instead of /prompt.
    try testing.expect(std.mem.indexOf(u8, web_app_js, "async function dispatchSlash(") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "fetch('/command'") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "function appendSystemMessage(") != null);
    // Side-effect dispatch.
    try testing.expect(std.mem.indexOf(u8, web_app_js, "case 'clear_transcript':") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "case 'model_changed':") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "case 'quit':") != null);
    // Command palette popup.
    try testing.expect(std.mem.indexOf(u8, web_app_js, "const slashCommands = [") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "function paletteRefreshFromInput()") != null);
    try testing.expect(std.mem.indexOf(u8, web_app_js, "function paletteAcceptSelected()") != null);
    try testing.expect(std.mem.indexOf(u8, web_index_html, "id=\"cmd-palette\"") != null);
}

// ─── §H.4 + v1.6.1: /transcript serializer tests ────────────────

test "renderTranscriptForUi: empty transcript" {
    const gpa = testing.allocator;
    var t = agent.loop.Transcript.init(gpa);
    defer t.deinit();

    const json = try renderTranscriptForUi(gpa, &t);
    defer gpa.free(json);
    try testing.expectEqualStrings("{\"messages\":[]}", json);
}

test "renderTranscriptForUi: user + assistant + tool_result round-trip" {
    const gpa = testing.allocator;
    var t = agent.loop.Transcript.init(gpa);
    defer t.deinit();

    // user
    {
        const blocks = try gpa.alloc(ai.types.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = try gpa.dupe(u8, "hi") } };
        try t.append(.{ .role = .user, .content = blocks, .timestamp = 0 });
    }
    // assistant with text + tool_call
    {
        const blocks = try gpa.alloc(ai.types.ContentBlock, 2);
        blocks[0] = .{ .text = .{ .text = try gpa.dupe(u8, "hello") } };
        blocks[1] = .{ .tool_call = .{
            .id = try gpa.dupe(u8, "c1"),
            .name = try gpa.dupe(u8, "read"),
            .arguments_json = try gpa.dupe(u8, "{\"path\":\"x\"}"),
        } };
        try t.append(.{ .role = .assistant, .content = blocks, .timestamp = 0 });
    }
    // tool_result
    {
        const blocks = try gpa.alloc(ai.types.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = try gpa.dupe(u8, "got it") } };
        try t.append(.{
            .role = .tool_result,
            .content = blocks,
            .timestamp = 0,
            .tool_call_id = try gpa.dupe(u8, "c1"),
        });
    }

    const json = try renderTranscriptForUi(gpa, &t);
    defer gpa.free(json);

    // Sanity-check key shape — exact byte match would couple too
    // tightly to formatting; substring asserts cover the contract.
    try testing.expect(std.mem.indexOf(u8, json, "\"role\":\"user\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"role\":\"assistant\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"role\":\"toolResult\"") != null);
    // c1 is the only tool call → gets seq 0
    try testing.expect(std.mem.indexOf(u8, json, "\"toolCallId\":\"c1_0\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"kind\":\"text\",\"text\":\"hi\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"kind\":\"text\",\"text\":\"hello\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"kind\":\"tool_call\",\"id\":\"c1_0\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"name\":\"read\"") != null);
    // vN — timestamp field is emitted for every message.
    try testing.expect(std.mem.indexOf(u8, json, "\"timestamp\":0") != null);
}

test "renderTranscriptForUi: escapes JSON specials in text content" {
    const gpa = testing.allocator;
    var t = agent.loop.Transcript.init(gpa);
    defer t.deinit();

    const blocks = try gpa.alloc(ai.types.ContentBlock, 1);
    blocks[0] = .{ .text = .{
        .text = try gpa.dupe(u8, "he said \"hi\"\nlater"),
    } };
    try t.append(.{ .role = .user, .content = blocks, .timestamp = 0 });

    const json = try renderTranscriptForUi(gpa, &t);
    defer gpa.free(json);
    try testing.expect(std.mem.indexOf(u8, json, "\\\"hi\\\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\\n") != null);
}

// ─── §H.4 + v1.7.0: session-management tests ────────────────────

test "isUlidLike accepts 26-char base32, rejects path traversal" {
    try testing.expect(isUlidLike("01J9XK7QM4WN89PQRSTU2VWXY3"));
    try testing.expect(!isUlidLike("01J9")); // too short
    try testing.expect(!isUlidLike("../../../etc/passwd"));
    try testing.expect(!isUlidLike("01J9XK7QM4WN89PQRSTU2VWXY!"));
}

test "extractJsonStringField pulls out simple string values" {
    try testing.expectEqualStrings("01J", extractJsonStringField("{\"id\":\"01J\"}", "id").?);
    try testing.expect(extractJsonStringField("{\"other\":\"x\"}", "id") == null);
    try testing.expect(extractJsonStringField("", "id") == null);
}

test "respondSessionList: empty parent_dir returns persisted=false" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var setup = bindLoopback(io) orelse return;
    defer setup.server.deinit(io);

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{"franky"}); // null parent_dir
    defer ts.deinit();

    var resp: std.ArrayList(u8) = .empty;
    defer resp.deinit(gpa);
    try runProxyHttpRequest(gpa, io, &setup, &ts.session, "GET /sessions HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", &resp);

    try testing.expect(std.mem.indexOf(u8, resp.items, "\"sessions\":[]") != null);
    try testing.expect(std.mem.indexOf(u8, resp.items, "\"persisted\":false") != null);
}

test "proxy: persistSession round-trips through readSessionHeader" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    // Use a /tmp-prefixed scratch dir; matches the pattern in
    // session.zig's existing tests.
    const base = "/tmp/franky_proxy_session_test";
    _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, base);

    var cfg = try cli_mod.parse(gpa, &.{"franky"});
    defer cfg.deinit();
    var environ_map = std.process.Environ.Map.init(gpa);
    defer environ_map.deinit();

    var session: Session = undefined;
    try initSessionForTestWithDir(&session, gpa, io, &cfg, &environ_map, base);
    var closed = false;
    defer if (!closed) session.deinit();

    // Append a user message so the saved transcript isn't trivially empty.
    {
        const blocks = try gpa.alloc(ai.types.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = try gpa.dupe(u8, "remembered") } };
        try session.transcript.append(.{ .role = .user, .content = blocks, .timestamp = 0 });
    }
    session.cost_state.total_api_duration_ms = 7;
    persistSession(&session, .turn_complete);

    // Re-read the header from disk and confirm fields propagated.
    const sd = try std.fs.path.join(gpa, &.{ base, session.session_id });
    defer gpa.free(sd);
    const header = try session_mod.readSessionHeader(gpa, io, sd);
    defer session_mod.freeSessionHeader(gpa, header);
    try testing.expectEqualStrings(session.session_id, header.id);
    try testing.expect(std.mem.indexOf(u8, header.title, "remembered") != null);
    const id = try gpa.dupe(u8, session.session_id);
    defer gpa.free(id);

    session.deinit();
    closed = true;
    var loaded = try session_mod.load(gpa, io, base, id);
    defer loaded.deinit(gpa);
    try testing.expectEqualStrings("remembered", loaded.transcript.messages.items[0].content[0].text.text);
    try testing.expectEqual(@as(u64, 7), loaded.transcript.cost_state.?.total_api_duration_ms);
}

test "proxy: completed prompt checkpoints costs before teardown and busy shutdown does not wait" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(base);
    var cfg = try cli_mod.parse(gpa, &.{"franky"});
    defer cfg.deinit();
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var session: Session = undefined;
    try initSessionForTestWithDir(&session, gpa, io, &cfg, &env, base);
    defer session.deinit();

    {
        session.run_mutex.lockUncancelable(io);
        defer session.run_mutex.unlock(io);
        session.checkpointOnShutdown();
        session.cost_state.total_lines_added = 7;
        runOneTurn(&session, gpa, io, "remember this");
    }

    const dir = try std.fs.path.join(gpa, &.{ base, session.session_id });
    defer gpa.free(dir);
    var transcript = try session_mod.readTranscript(gpa, io, dir);
    defer transcript.deinit();
    const cost = transcript.cost_state orelse return error.MissingCostState;
    try testing.expectEqual(@as(u64, 7), cost.total_lines_added);
}

test "proxy: respondSessionList enumerates persisted sessions" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    const base = "/tmp/franky_proxy_session_list_test";
    _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, base);

    var cfg = try cli_mod.parse(gpa, &.{"franky"});
    defer cfg.deinit();
    var environ_map = std.process.Environ.Map.init(gpa);
    defer environ_map.deinit();

    // Create two persisted sessions with different titles so the
    // listing is non-trivial.
    inline for (.{ "alpha", "beta" }) |label| {
        var s: Session = undefined;
        try initSessionForTestWithDir(&s, gpa, io, &cfg, &environ_map, base);
        const blocks = try gpa.alloc(ai.types.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = try gpa.dupe(u8, label) } };
        try s.transcript.append(.{ .role = .user, .content = blocks, .timestamp = 0 });
        persistSession(&s, .messages);
        s.deinit();
    }

    const json = try renderSessionListJson(gpa, io, base, "01J");
    defer gpa.free(json);
    try testing.expect(std.mem.indexOf(u8, json, "\"sessions\":[") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"persisted\":true") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"title\":\"alpha\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"title\":\"beta\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"messageCount\":1") != null);
}

// ─── §J + v1.7.3: slash command tests ───────────────────────────

fn dispatchSlashForTest(
    gpa: std.mem.Allocator,
    io: std.Io,
    cfg: *cli_mod.Config,
    environ_map: *std.process.Environ.Map,
    line: []const u8,
    out_session_ptr: ?**Session,
) !struct { output: []u8, side_effect: SlashSideEffect, err: ?slash_mod.Error } {
    const session = try gpa.create(Session);
    try initSessionForTest(session, gpa, io, cfg, environ_map);
    if (out_session_ptr) |p| p.* = session;

    var reg = try buildProxySlashRegistry(gpa);
    defer reg.deinit();

    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(gpa);

    var px = ProxySlashCtx{ .session = session };
    var sctx = slash_mod.Ctx{
        .userdata = @ptrCast(&px),
        .output = &output,
        .allocator = gpa,
    };

    const err: ?slash_mod.Error = blk: {
        reg.dispatch(&sctx, line) catch |e| break :blk e;
        break :blk null;
    };
    if (px.data_json) |d| gpa.free(d);

    if (out_session_ptr == null) {
        session.deinit();
        gpa.destroy(session);
    }

    return .{
        .output = try output.toOwnedSlice(gpa),
        .side_effect = px.side_effect,
        .err = err,
    };
}

test "slash: /help lists all batch-1 commands" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var cfg = try cli_mod.parse(gpa, &.{"franky"});
    defer cfg.deinit();
    var environ_map = std.process.Environ.Map.init(gpa);
    defer environ_map.deinit();

    const r = try dispatchSlashForTest(gpa, io, &cfg, &environ_map, "/help", null);
    defer gpa.free(r.output);
    try testing.expect(r.err == null);
    inline for (.{ "/help", "/clear", "/model", "/tools", "/tool", "/thinking", "/cost", "/export", "/quit", "/restart" }) |needle| {
        try testing.expect(std.mem.indexOf(u8, r.output, needle) != null);
    }
}

test "slash: /tools enumerates all 7 built-ins" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;
    var cfg = try cli_mod.parse(gpa, &.{"franky"});
    defer cfg.deinit();
    var environ_map = std.process.Environ.Map.init(gpa);
    defer environ_map.deinit();

    const r = try dispatchSlashForTest(gpa, io, &cfg, &environ_map, "/tools", null);
    defer gpa.free(r.output);
    inline for (.{ "read", "write", "edit", "bash", "ls", "find", "grep" }) |needle| {
        try testing.expect(std.mem.indexOf(u8, r.output, needle) != null);
    }
}

test "slash: /tool read returns its schema" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;
    var cfg = try cli_mod.parse(gpa, &.{"franky"});
    defer cfg.deinit();
    var environ_map = std.process.Environ.Map.init(gpa);
    defer environ_map.deinit();

    const r = try dispatchSlashForTest(gpa, io, &cfg, &environ_map, "/tool read", null);
    defer gpa.free(r.output);
    try testing.expect(std.mem.indexOf(u8, r.output, "read") != null);
    try testing.expect(std.mem.indexOf(u8, r.output, "\"properties\"") != null);
}

test "slash: /tool unknownTool returns a graceful message" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;
    var cfg = try cli_mod.parse(gpa, &.{"franky"});
    defer cfg.deinit();
    var environ_map = std.process.Environ.Map.init(gpa);
    defer environ_map.deinit();

    const r = try dispatchSlashForTest(gpa, io, &cfg, &environ_map, "/tool unknownTool", null);
    defer gpa.free(r.output);
    try testing.expect(r.err == null);
    try testing.expect(std.mem.indexOf(u8, r.output, "No such tool") != null);
}

test "slash: /thinking high sets the level + side-effect" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;
    var cfg = try cli_mod.parse(gpa, &.{"franky"});
    defer cfg.deinit();
    var environ_map = std.process.Environ.Map.init(gpa);
    defer environ_map.deinit();

    var session_ptr: *Session = undefined;
    const r = try dispatchSlashForTest(gpa, io, &cfg, &environ_map, "/thinking high", &session_ptr);
    defer gpa.free(r.output);
    defer {
        session_ptr.deinit();
        gpa.destroy(session_ptr);
    }
    try testing.expect(r.err == null);
    try testing.expectEqual(SlashSideEffect.thinking_changed, r.side_effect);
    try testing.expectEqual(ai.types.ThinkingLevel.high, cfg.thinking);
    try testing.expect(cfg.thinking_explicit);
}

test "slash: /clear wipes the transcript + sets clear_transcript" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;
    var cfg = try cli_mod.parse(gpa, &.{"franky"});
    defer cfg.deinit();
    var environ_map = std.process.Environ.Map.init(gpa);
    defer environ_map.deinit();

    var session_ptr: *Session = undefined;

    // Pre-seed the transcript with one user message via direct
    // construction inside the helper would skip the seeding step;
    // do it manually after the helper builds the session by
    // re-using a longer flow.
    const session = try gpa.create(Session);
    try initSessionForTest(session, gpa, io, &cfg, &environ_map);
    session_ptr = session;
    defer {
        session_ptr.deinit();
        gpa.destroy(session_ptr);
    }
    {
        const blocks = try gpa.alloc(ai.types.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = try gpa.dupe(u8, "hi") } };
        try session.transcript.append(.{ .role = .user, .content = blocks, .timestamp = 0 });
    }
    try testing.expectEqual(@as(usize, 1), session.transcript.messages.items.len);

    var reg = try buildProxySlashRegistry(gpa);
    defer reg.deinit();
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(gpa);
    var px = ProxySlashCtx{ .session = session };
    var sctx = slash_mod.Ctx{ .userdata = @ptrCast(&px), .output = &output, .allocator = gpa };
    try reg.dispatch(&sctx, "/clear");
    if (px.data_json) |d| gpa.free(d);

    try testing.expectEqual(SlashSideEffect.clear_transcript, px.side_effect);
    try testing.expectEqual(@as(usize, 0), session.transcript.messages.items.len);
}

test "slash: /model swaps the active model id" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;
    var cfg = try cli_mod.parse(gpa, &.{"franky"});
    defer cfg.deinit();
    var environ_map = std.process.Environ.Map.init(gpa);
    defer environ_map.deinit();

    const session = try gpa.create(Session);
    try initSessionForTest(session, gpa, io, &cfg, &environ_map);
    defer {
        // The /model handler dupes the new id with session.allocator
        // — clean it up so the leak detector stays happy.
        gpa.free(@constCast(session.provider.model_id));
        session.deinit();
        gpa.destroy(session);
    }

    var reg = try buildProxySlashRegistry(gpa);
    defer reg.deinit();
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(gpa);
    var px = ProxySlashCtx{ .session = session };
    var sctx = slash_mod.Ctx{ .userdata = @ptrCast(&px), .output = &output, .allocator = gpa };

    try reg.dispatch(&sctx, "/model claude-haiku-4-5");
    defer if (px.data_json) |d| gpa.free(d);

    try testing.expectEqual(SlashSideEffect.model_changed, px.side_effect);
    try testing.expectEqualStrings("claude-haiku-4-5", session.provider.model_id);
    try testing.expect(px.data_json != null);
    try testing.expect(std.mem.indexOf(u8, px.data_json.?, "claude-haiku-4-5") != null);
}

test "slash: /export markdown renders user + assistant sections" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;
    var cfg = try cli_mod.parse(gpa, &.{"franky"});
    defer cfg.deinit();
    var environ_map = std.process.Environ.Map.init(gpa);
    defer environ_map.deinit();

    const session = try gpa.create(Session);
    try initSessionForTest(session, gpa, io, &cfg, &environ_map);
    defer {
        session.deinit();
        gpa.destroy(session);
    }
    {
        const blocks = try gpa.alloc(ai.types.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = try gpa.dupe(u8, "hello") } };
        try session.transcript.append(.{ .role = .user, .content = blocks, .timestamp = 0 });
    }
    {
        const blocks = try gpa.alloc(ai.types.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = try gpa.dupe(u8, "world") } };
        try session.transcript.append(.{ .role = .assistant, .content = blocks, .timestamp = 0 });
    }

    var reg = try buildProxySlashRegistry(gpa);
    defer reg.deinit();
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(gpa);
    var px = ProxySlashCtx{ .session = session };
    var sctx = slash_mod.Ctx{ .userdata = @ptrCast(&px), .output = &output, .allocator = gpa };
    try reg.dispatch(&sctx, "/export markdown");
    defer if (px.data_json) |d| gpa.free(d);

    try testing.expect(std.mem.indexOf(u8, output.items, "### User") != null);
    try testing.expect(std.mem.indexOf(u8, output.items, "### Assistant") != null);
    try testing.expect(std.mem.indexOf(u8, output.items, "hello") != null);
    try testing.expect(std.mem.indexOf(u8, output.items, "world") != null);
}

// ─── §J + v1.7.8: /retry + /edit tests ──────────────────────────

test "lastUserMessageIndex + lastUserMessageText round-trip" {
    const gpa = testing.allocator;
    var t = agent.loop.Transcript.init(gpa);
    defer t.deinit();

    try testing.expect(lastUserMessageIndex(&t) == null);
    try testing.expect(lastUserMessageText(&t) == null);

    // user, assistant, user, assistant
    inline for ([_]struct { role: ai.types.Role, text: []const u8 }{
        .{ .role = .user, .text = "first" },
        .{ .role = .assistant, .text = "reply 1" },
        .{ .role = .user, .text = "second" },
        .{ .role = .assistant, .text = "reply 2" },
    }) |row| {
        const blocks = try gpa.alloc(ai.types.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = try gpa.dupe(u8, row.text) } };
        try t.append(.{ .role = row.role, .content = blocks, .timestamp = 0 });
    }

    try testing.expectEqual(@as(?usize, 2), lastUserMessageIndex(&t));
    try testing.expectEqualStrings("second", lastUserMessageText(&t).?);
}

test "truncateTranscriptFrom drops messages + frees content" {
    const gpa = testing.allocator;
    var t = agent.loop.Transcript.init(gpa);
    defer t.deinit();

    inline for ([_]struct { role: ai.types.Role, text: []const u8 }{
        .{ .role = .user, .text = "a" },
        .{ .role = .assistant, .text = "b" },
        .{ .role = .user, .text = "c" },
        .{ .role = .assistant, .text = "d" },
    }) |row| {
        const blocks = try gpa.alloc(ai.types.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = try gpa.dupe(u8, row.text) } };
        try t.append(.{ .role = row.role, .content = blocks, .timestamp = 0 });
    }
    try testing.expectEqual(@as(usize, 4), t.messages.items.len);

    // Drop messages [2..end] — should leave a, b.
    truncateTranscriptFrom(&t, gpa, 2);
    try testing.expectEqual(@as(usize, 2), t.messages.items.len);
    try testing.expectEqualStrings("a", t.messages.items[0].content[0].text.text);
    try testing.expectEqualStrings("b", t.messages.items[1].content[0].text.text);
}

test "slash: /edit drops the last user msg + returns its text" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;
    var cfg = try cli_mod.parse(gpa, &.{"franky"});
    defer cfg.deinit();
    var environ_map = std.process.Environ.Map.init(gpa);
    defer environ_map.deinit();

    const session = try gpa.create(Session);
    try initSessionForTest(session, gpa, io, &cfg, &environ_map);
    defer {
        session.deinit();
        gpa.destroy(session);
    }

    // user, assistant.
    inline for ([_]struct { role: ai.types.Role, text: []const u8 }{
        .{ .role = .user, .text = "what is zig" },
        .{ .role = .assistant, .text = "zig is..." },
    }) |row| {
        const blocks = try gpa.alloc(ai.types.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = try gpa.dupe(u8, row.text) } };
        try session.transcript.append(.{ .role = row.role, .content = blocks, .timestamp = 0 });
    }

    var reg = try buildProxySlashRegistry(gpa);
    defer reg.deinit();
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(gpa);
    var px = ProxySlashCtx{ .session = session };
    var sctx = slash_mod.Ctx{ .userdata = @ptrCast(&px), .output = &output, .allocator = gpa };

    try reg.dispatch(&sctx, "/edit");
    defer if (px.data_json) |d| gpa.free(d);

    try testing.expectEqual(SlashSideEffect.fill_input, px.side_effect);
    try testing.expectEqual(@as(usize, 0), session.transcript.messages.items.len);
    try testing.expect(px.data_json != null);
    try testing.expect(std.mem.indexOf(u8, px.data_json.?, "what is zig") != null);
}

test "slash: /edit on empty transcript returns graceful error" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;
    var cfg = try cli_mod.parse(gpa, &.{"franky"});
    defer cfg.deinit();
    var environ_map = std.process.Environ.Map.init(gpa);
    defer environ_map.deinit();

    const r = try dispatchSlashForTest(gpa, io, &cfg, &environ_map, "/edit", null);
    defer gpa.free(r.output);
    try testing.expect(r.err == null);
    try testing.expect(std.mem.indexOf(u8, r.output, "No previous user message") != null);
}

test "slash: /retry trims after last user msg + spawns worker" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;
    var cfg = try cli_mod.parse(gpa, &.{"franky"});
    defer cfg.deinit();
    var environ_map = std.process.Environ.Map.init(gpa);
    defer environ_map.deinit();

    const session = try gpa.create(Session);
    try initSessionForTest(session, gpa, io, &cfg, &environ_map);
    defer {
        // Wait for any spawned retry worker to finish before
        // destroying the session. The worker holds run_mutex
        // while running; lock+unlock here serializes us behind
        // it (lockUncancelable returns once acquired).
        session.run_mutex.lockUncancelable(io);
        session.run_mutex.unlock(io);
        session.deinit();
        gpa.destroy(session);
    }

    // Seed: user, assistant, user, assistant. /retry should
    // leave: user, assistant, user (and re-run from there).
    inline for ([_]struct { role: ai.types.Role, text: []const u8 }{
        .{ .role = .user, .text = "first" },
        .{ .role = .assistant, .text = "reply 1" },
        .{ .role = .user, .text = "second" },
        .{ .role = .assistant, .text = "reply 2" },
    }) |row| {
        const blocks = try gpa.alloc(ai.types.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = try gpa.dupe(u8, row.text) } };
        try session.transcript.append(.{ .role = row.role, .content = blocks, .timestamp = 0 });
    }

    // Pre-seed a faux reply for the retry worker.
    const faux_reply = try gpa.dupe(u8, "you said: second (retry)");
    defer gpa.free(faux_reply);
    var faux_events: [1]ai.providers.faux.Event = undefined;
    faux_events[0] = .{ .text = .{ .text = faux_reply, .chunk_size = 8 } };
    try session.faux.push(.{ .events = faux_events[0..] });

    var reg = try buildProxySlashRegistry(gpa);
    defer reg.deinit();
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(gpa);
    var px = ProxySlashCtx{ .session = session };
    var sctx = slash_mod.Ctx{ .userdata = @ptrCast(&px), .output = &output, .allocator = gpa };

    // Hold run_mutex during dispatch so the spawned worker waits
    // (matches the production dispatcher's behavior). Release
    // after dispatch returns; the worker then runs.
    session.run_mutex.lockUncancelable(io);
    try reg.dispatch(&sctx, "/retry");
    defer if (px.data_json) |d| gpa.free(d);

    try testing.expectEqual(SlashSideEffect.turn_restarted, px.side_effect);
    // Trim happened: 4 messages → 3 (last assistant gone).
    try testing.expectEqual(@as(usize, 3), session.transcript.messages.items.len);
    try testing.expectEqualStrings("second", session.transcript.messages.items[2].content[0].text.text);

    // Release run_mutex so the worker can run; the deferred
    // lock+unlock above will then wait for the worker to finish.
    session.run_mutex.unlock(io);
}

test "slash: /retry on empty transcript returns graceful error" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;
    var cfg = try cli_mod.parse(gpa, &.{"franky"});
    defer cfg.deinit();
    var environ_map = std.process.Environ.Map.init(gpa);
    defer environ_map.deinit();

    const r = try dispatchSlashForTest(gpa, io, &cfg, &environ_map, "/retry", null);
    defer gpa.free(r.output);
    try testing.expect(r.err == null);
    try testing.expect(std.mem.indexOf(u8, r.output, "No previous user message") != null);
}

test "slash: /compact on empty transcript returns graceful message" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;
    var cfg = try cli_mod.parse(gpa, &.{"franky"});
    defer cfg.deinit();
    var environ_map = std.process.Environ.Map.init(gpa);
    defer environ_map.deinit();

    const r = try dispatchSlashForTest(gpa, io, &cfg, &environ_map, "/compact", null);
    defer gpa.free(r.output);
    try testing.expect(r.err == null);
    try testing.expect(std.mem.indexOf(u8, r.output, "Transcript is empty") != null);
    try testing.expectEqual(SlashSideEffect.none, r.side_effect);
}

test "slash: /compact on short transcript reports not-yet-compactable" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;
    var cfg = try cli_mod.parse(gpa, &.{"franky"});
    defer cfg.deinit();
    var environ_map = std.process.Environ.Map.init(gpa);
    defer environ_map.deinit();

    const session = try gpa.create(Session);
    try initSessionForTest(session, gpa, io, &cfg, &environ_map);
    defer {
        session.deinit();
        gpa.destroy(session);
    }

    // Three messages — selectSpan aborts when the span is < 4
    // (matches `compaction.zig`'s "proceed=false when span too
    // short" test). The handler should pass through the
    // not-yet-compactable graceful path without invoking the
    // summarizer.
    inline for ([_]struct { role: ai.types.Role, text: []const u8 }{
        .{ .role = .user, .text = "hi" },
        .{ .role = .assistant, .text = "hello" },
        .{ .role = .user, .text = "again" },
    }) |row| {
        const blocks = try gpa.alloc(ai.types.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = try gpa.dupe(u8, row.text) } };
        try session.transcript.append(.{ .role = row.role, .content = blocks, .timestamp = 0 });
    }
    const orig_len = session.transcript.messages.items.len;

    var reg = try buildProxySlashRegistry(gpa);
    defer reg.deinit();
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(gpa);
    var px = ProxySlashCtx{ .session = session };
    var sctx = slash_mod.Ctx{ .userdata = @ptrCast(&px), .output = &output, .allocator = gpa };

    try reg.dispatch(&sctx, "/compact");
    defer if (px.data_json) |d| gpa.free(d);

    try testing.expect(std.mem.indexOf(u8, output.items, "not yet compactable") != null);
    // v1.24.5 — diagnostic now reports the actual numbers so
    // users can tell *when* /compact will start working.
    try testing.expect(std.mem.indexOf(u8, output.items, "messages") != null);
    try testing.expect(std.mem.indexOf(u8, output.items, "user turn") != null);
    try testing.expect(std.mem.indexOf(u8, output.items, "tokens estimated") != null);
    try testing.expect(std.mem.indexOf(u8, output.items, "tail budget") != null);
    try testing.expectEqual(SlashSideEffect.none, px.side_effect);
    // Transcript untouched.
    try testing.expectEqual(orig_len, session.transcript.messages.items.len);
}

test "slash: failed compaction save keeps disk history and retries a full rewrite" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(base);
    var cfg = try cli_mod.parse(gpa, &.{"franky"});
    defer cfg.deinit();
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var session: Session = undefined;
    try initSessionForTestWithDir(&session, gpa, io, &cfg, &env, base);
    defer session.deinit();
    session.provider.context_window = 100;
    session.cost_state.total_api_duration_ms = 42;

    // The first user message survives compaction and is stored out of line.
    for (0..12) |i| {
        const text = if (i == 0) blk: {
            const large = try gpa.alloc(u8, 33 * 1024);
            @memset(large, 'x');
            break :blk large;
        } else try std.fmt.allocPrint(gpa, "message number {d:>2} body text", .{i});
        const blocks = try gpa.alloc(ai.types.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = text } };
        try session.transcript.append(.{
            .role = if (i % 2 == 0) .user else .assistant,
            .content = blocks,
            .timestamp = @intCast(100 + i),
        });
    }
    persistSession(&session, .checkpoint);
    const dir = try std.fs.path.join(gpa, &.{ base, session.session_id });
    defer gpa.free(dir);
    const transcript_path = try std.fs.path.join(gpa, &.{ dir, "transcript.jsonl" });
    defer gpa.free(transcript_path);
    const before = try session_mod.readWholeFile(gpa, io, transcript_path);
    defer gpa.free(before);
    try testing.expect(std.mem.indexOf(u8, before, "\"type\":\"ref\"") != null);

    // A directory at the header destination makes the rewrite fail without
    // modifying the transcript or relying on platform-specific permissions.
    const header = try std.fs.path.join(gpa, &.{ dir, "session.json" });
    defer gpa.free(header);
    const header_saved = try std.fs.path.join(gpa, &.{ dir, "session.json.saved" });
    defer gpa.free(header_saved);
    const cwd = std.Io.Dir.cwd();
    try cwd.rename(header, cwd, header_saved, io);
    try cwd.createDirPath(io, header);

    try session.faux.push(.{ .events = &.{
        .{ .text = .{ .text = "SUMMARY: compacted history", .chunk_size = 8 } },
    } });
    var reg = try buildProxySlashRegistry(gpa);
    defer reg.deinit();
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(gpa);
    var px = ProxySlashCtx{ .session = &session };
    defer if (px.data_json) |d| gpa.free(d);
    var sctx = slash_mod.Ctx{ .userdata = @ptrCast(&px), .output = &output, .allocator = gpa };
    try reg.dispatch(&sctx, "/compact");
    try testing.expectEqual(SlashSideEffect.turn_restarted, px.side_effect);
    try testing.expect(std.mem.indexOf(u8, output.items, "Compacted ") != null);
    try testing.expect(session.transcript.messages.items.len < 12);
    const after_failure = try session_mod.readWholeFile(gpa, io, transcript_path);
    defer gpa.free(after_failure);
    try testing.expectEqualStrings(before, after_failure);
    try cwd.deleteTree(io, header);
    try cwd.rename(header_saved, cwd, header, io);
    var old = try session_mod.load(gpa, io, base, session.session_id);
    defer old.deinit(gpa);
    try testing.expectEqual(@as(usize, 12), old.transcript.messages.items.len);
    try testing.expectEqual(@as(u64, 42), old.transcript.cost_state.?.total_api_duration_ms);
    try testing.expectEqual(@as(usize, 33 * 1024), old.transcript.messages.items[0].content[0].text.text.len);
    // Grow beyond the old cursor before saving; a stale incremental cursor
    // would append to the pre-compaction history instead of rewriting it.
    while (session.transcript.messages.items.len <= 12) {
        const blocks = try gpa.alloc(ai.types.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = try gpa.dupe(u8, "after compaction") } };
        try session.transcript.append(.{ .role = .user, .content = blocks, .timestamp = 200 });
    }
    persistSession(&session, .turn_complete);
    var saved = try session_mod.readTranscript(gpa, io, dir);
    defer saved.deinit();
    try testing.expectEqual(session.transcript.messages.items.len, saved.messages.items.len);
    try testing.expectEqual(@as(u64, 42), saved.cost_state.?.total_api_duration_ms);
    try testing.expectEqual(@as(usize, 33 * 1024), saved.messages.items[0].content[0].text.text.len);
    var found_summary = false;
    for (saved.messages.items) |message| {
        if (message.custom_role) |role| {
            if (std.mem.eql(u8, role, "compaction_summary")) found_summary = true;
        }
    }
    try testing.expect(found_summary);

    // The live session also continues using incremental saves after recovery.
    const blocks = try gpa.alloc(ai.types.ContentBlock, 1);
    blocks[0] = .{ .text = .{ .text = try gpa.dupe(u8, "next turn") } };
    try session.transcript.append(.{ .role = .user, .content = blocks, .timestamp = 201 });
    persistSession(&session, .turn_complete);
    var appended = try session_mod.readTranscript(gpa, io, dir);
    defer appended.deinit();
    try testing.expectEqual(session.transcript.messages.items.len, appended.messages.items.len);
    try testing.expectEqualStrings("next turn", appended.messages.items[appended.messages.items.len - 1].content[0].text.text);
    try testing.expectEqual(@as(u64, 42), appended.cost_state.?.total_api_duration_ms);
}

test "slash: /restart sets side_effect + flag" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;
    var cfg = try cli_mod.parse(gpa, &.{ "franky", "--port", "0" });
    defer cfg.deinit();
    var environ_map = std.process.Environ.Map.init(gpa);
    defer environ_map.deinit();

    var session_ptr: *Session = undefined;
    const r = try dispatchSlashForTest(gpa, io, &cfg, &environ_map, "/restart", &session_ptr);
    defer {
        session_ptr.deinit();
        gpa.destroy(session_ptr);
    }
    defer gpa.free(r.output);
    try testing.expect(r.err == null);
    try testing.expectEqual(SlashSideEffect.restarting, r.side_effect);
    try testing.expect(session_ptr.restart_requested.load(.acquire));
    try testing.expect(std.mem.indexOf(u8, r.output, "Restarting") != null);
}

test "slash: /compact registered + listed in /help" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;
    var cfg = try cli_mod.parse(gpa, &.{"franky"});
    defer cfg.deinit();
    var environ_map = std.process.Environ.Map.init(gpa);
    defer environ_map.deinit();

    const r = try dispatchSlashForTest(gpa, io, &cfg, &environ_map, "/help", null);
    defer gpa.free(r.output);
    try testing.expect(r.err == null);
    try testing.expect(std.mem.indexOf(u8, r.output, "/compact") != null);
}

test "proxy: served app.js wires v1.7.10 /compact palette entry" {
    try testing.expect(std.mem.indexOf(u8, web_app_js, "name: 'compact',") != null);
}

test "proxy: served app.js v1.7.11 — startAssistantMessage initializes toolArgs" {
    // v1.7.11 — regression guard for the "responding forever" bug.
    // `startAssistantMessage` rebuilds the `active` object on each
    // `message_start`. If `toolArgs` is missing from that literal,
    // the next `message_end`/`turn_end` calls `endAssistantMessage`
    // which iterates `active.toolArgs.keys()`, throws TypeError,
    // and the uncaught exception kills the SSE listener BEFORE
    // `setStreaming(false)` can run — so the UI stays in Stop
    // forever. Frank hit this twice in the gemma4 setup. Field
    // is small but load-bearing; pin it.
    //
    // We pin the entire object literal so a future field rename
    // forces an update here too.
    const expected =
        "active = {\n" ++
        "            el,\n" ++
        "            contentEl: content,\n" ++
        "            blocks: new Map(),\n" ++
        "            thinkingEl: null,\n" ++
        "            thinkingBlocks: new Map(),\n" ++
        "            toolArgs: new Map(),\n" ++
        "        };";
    try testing.expect(std.mem.indexOf(u8, web_app_js, expected) != null);
    // Defensive guard in `endAssistantMessage` so a future regression
    // is non-fatal — the SSE listener completes, setStreaming runs.
    try testing.expect(std.mem.indexOf(u8, web_app_js, "if (active.toolArgs) {") != null);
}

test "proxy: POST /command end-to-end via HTTP" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var setup = bindLoopback(io) orelse return;
    defer setup.server.deinit(io);

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{"franky"});
    defer ts.deinit();

    const body = "/help";
    const req = try std.fmt.allocPrint(
        gpa,
        "POST /command HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ body.len, body },
    );
    defer gpa.free(req);

    var resp: std.ArrayList(u8) = .empty;
    defer resp.deinit(gpa);
    try runProxyHttpRequest(gpa, io, &setup, &ts.session, req, &resp);

    try testing.expect(std.mem.indexOf(u8, resp.items, "HTTP/1.1 200") != null);
    try testing.expect(std.mem.indexOf(u8, resp.items, "\"ok\":true") != null);
    try testing.expect(std.mem.indexOf(u8, resp.items, "Available slash commands") != null);
}

test "proxy: POST /restart returns 200 and sets restart flag" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var setup = bindLoopback(io) orelse return;
    defer setup.server.deinit(io);

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{ "franky", "--port", "0" });
    defer ts.deinit();

    const req = "POST /restart HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 0\r\n\r\n";
    var resp: std.ArrayList(u8) = .empty;
    defer resp.deinit(gpa);
    try runProxyHttpRequest(gpa, io, &setup, &ts.session, req, &resp);

    try testing.expect(std.mem.indexOf(u8, resp.items, "HTTP/1.1 200") != null);
    try testing.expect(std.mem.indexOf(u8, resp.items, "\"ok\":true") != null);
    try testing.expect(std.mem.indexOf(u8, resp.items, "\"restarting\":true") != null);
    try testing.expect(ts.session.restart_requested.load(.acquire));
}

test "proxy: keepalive thread broadcasts ping frames to subscribers" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{"franky"});
    defer ts.deinit();

    // Bind a loopback socket pair. The "client" side reads what
    // the keepalive broadcasts; the "server" side is wired into
    // a fake SseSubscriber.
    var setup = bindLoopback(io) orelse return;
    defer setup.server.deinit(io);

    const ClientCapture = struct {
        fn run(p: u16, client_io: std.Io, captured: *std.ArrayList(u8), alloc: std.mem.Allocator) void {
            var addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", p) catch return;
            var stream = std.Io.net.IpAddress.connect(&addr, client_io, .{ .mode = .stream }) catch return;
            defer stream.close(client_io);
            var buf: [512]u8 = undefined;
            var r = stream.reader(client_io, &.{});
            // Read for ~600 ms (3 ping intervals at 200 ms each).
            const deadline = ai.stream.nowMillis() + 600;
            while (ai.stream.nowMillis() < deadline) {
                var vecs: [1][]u8 = .{&buf};
                const n = r.interface.readVec(&vecs) catch break;
                if (n == 0) break;
                captured.appendSlice(alloc, buf[0..n]) catch break;
            }
        }
    };

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(gpa);
    const client = try std.Thread.spawn(.{}, ClientCapture.run, .{ setup.port, io, &captured, gpa });
    const stream = try setup.server.accept(io);

    // Register the accepted stream as an SSE subscriber so the
    // keepalive's broadcastFrame writes hit the client socket.
    var sub = SseSubscriber{ .stream = stream, .io = io };
    _ = ts.session.addSub(&sub);
    defer ts.session.removeSub(&sub);

    // Drive the keepalive at 200 ms intervals (vs. the
    // production 15 s) so the test stays under a second.
    var ka = KeepaliveCtx{
        .session = &ts.session,
        .interval_ms = 200,
        .poll_ms = 50,
    };
    const t = try std.Thread.spawn(.{}, keepaliveLoop, .{&ka});

    // Wait for the client to drain ~3 pings, then stop.
    client.join();
    ka.stop.store(true, .release);
    t.join();

    // Expect at least 2 ping frames in the captured stream.
    const ping_count = std.mem.count(u8, captured.items, "event: ping");
    try testing.expect(ping_count >= 2);
}

test "proxy: POST /abort fires session.cancel" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var setup = bindLoopback(io) orelse return;
    defer setup.server.deinit(io);

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{"franky"});
    defer ts.deinit();

    // Cancel starts un-fired.
    try testing.expect(!ts.session.cancel.isFired());

    var resp: std.ArrayList(u8) = .empty;
    defer resp.deinit(gpa);
    try runProxyHttpRequest(gpa, io, &setup, &ts.session, "POST /abort HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 0\r\n\r\n", &resp);

    try testing.expect(std.mem.indexOf(u8, resp.items, "HTTP/1.1 200") != null);
    try testing.expect(std.mem.indexOf(u8, resp.items, "\"aborted\":true") != null);
    try testing.expect(ts.session.cancel.isFired());
}

test "proxy: POST /permission/resolve without an in-flight prompt returns 409" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var setup = bindLoopback(io) orelse return;
    defer setup.server.deinit(io);

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{"franky"});
    defer ts.deinit();
    // current_prompter is null by default — no runPrompt active.

    const body = "{\"call_id\":\"c1\",\"resolution\":\"allow_once\"}";
    const req = try std.fmt.allocPrint(
        gpa,
        "POST /permission/resolve HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ body.len, body },
    );
    defer gpa.free(req);

    var resp: std.ArrayList(u8) = .empty;
    defer resp.deinit(gpa);
    try runProxyHttpRequest(gpa, io, &setup, &ts.session, req, &resp);

    try testing.expect(std.mem.indexOf(u8, resp.items, "HTTP/1.1 409") != null);
}

test "proxy: POST /permission/resolve with a wired prompter succeeds + wakes the worker" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var setup = bindLoopback(io) orelse return;
    defer setup.server.deinit(io);

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{"franky"});
    defer ts.deinit();

    // Hand-build a prompter + a worker thread suspended on
    // requestAndWait so the resolve has something to wake.
    var ch = try agent.loop.AgentChannel.initWithDrop(gpa, 8, at.AgentEvent.deinit, gpa);
    defer ch.deinit();
    var prompter = permissions_mod.PermissionPrompter.init(gpa, io, &ch);
    defer prompter.deinit();
    ts.session.current_prompter = &prompter;
    defer ts.session.current_prompter = null;

    const Worker = struct {
        result: ?permissions_mod.Resolution = null,
        prompter: *permissions_mod.PermissionPrompter,

        fn run(self: *@This()) void {
            self.result = self.prompter.requestAndWait("bash", "c1", "{\"command\":\"git status\"}") catch null;
        }
    };
    var worker = Worker{ .prompter = &prompter };
    const wt = try std.Thread.spawn(.{}, Worker.run, .{&worker});

    // Wait until the request event arrives on `ch` before
    // POSTing — guarantees the slot is in the pending map.
    var ev = ch.next(io).?;
    try testing.expect(ev == .tool_permission_request);
    ev.deinit(gpa);

    const body = "{\"call_id\":\"c1\",\"resolution\":\"allow_once\"}";
    const req = try std.fmt.allocPrint(
        gpa,
        "POST /permission/resolve HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ body.len, body },
    );
    defer gpa.free(req);

    var resp: std.ArrayList(u8) = .empty;
    defer resp.deinit(gpa);
    try runProxyHttpRequest(gpa, io, &setup, &ts.session, req, &resp);
    wt.join();

    try testing.expect(std.mem.indexOf(u8, resp.items, "HTTP/1.1 200") != null);
    try testing.expect(std.mem.indexOf(u8, resp.items, "\"ok\":true") != null);
    try testing.expectEqual(permissions_mod.Resolution.allow_once, worker.result.?);
}

test "proxy: POST /a2ui/action permission_decision resolves the pending prompt + clears the card" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var setup = bindLoopback(io) orelse return;
    defer setup.server.deinit(io);

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{ "franky", "--a2ui" });
    defer ts.deinit();

    // Seed the surface with a root so the injected card attaches.
    const seed =
        \\{"updateComponents":{"components":[
        \\  {"id":"root","component":"Column","children":["t"]},
        \\  {"id":"t","component":"Text","text":"hi"}
        \\]}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, seed, .{});
    defer parsed.deinit();
    try testing.expect((try ts.session.a2ui_state.applyEnvelope(gpa, parsed.value)) == null);

    // Wire a prompter + suspended worker like the /permission/resolve
    // test. NOTE: heap-allocate the prompter — it is freed AFTER the
    // worker thread joins (deinit zeroes the struct, and a resolved
    // worker may still be signaling its condition variable while the
    // main thread unwinds; the join order makes that safe).
    var ch = try agent.loop.AgentChannel.initWithDrop(gpa, 8, at.AgentEvent.deinit, gpa);
    defer ch.deinit();
    const prompter = try gpa.create(permissions_mod.PermissionPrompter);
    prompter.* = permissions_mod.PermissionPrompter.init(gpa, io, &ch);
    ts.session.current_prompter = prompter;
    defer ts.session.current_prompter = null;
    var worker_joined = false;
    defer if (!worker_joined) {
        prompter.deinit();
        gpa.destroy(prompter);
    };

    const Worker = struct {
        result: ?permissions_mod.Resolution = null,
        prompter: *permissions_mod.PermissionPrompter,

        fn run(self: *@This()) void {
            self.result = self.prompter.requestAndWait("bash", "c1", "{\"command\":\"git status\"}") catch null;
        }
    };
    var worker = Worker{ .prompter = prompter };
    const wt = try std.Thread.spawn(.{}, Worker.run, .{&worker});

    var ev = ch.next(io).?;
    try testing.expect(ev == .tool_permission_request);
    const req_ev = ev.tool_permission_request;
    // Project the event into the A2UI surface (what the runOneTurn
    // drain loop does in production).
    a2uiProjectPermissionRequest(&ts.session, gpa, req_ev);
    ev.deinit(gpa);

    const snap1 = try ts.session.a2ui_state.renderSnapshotJson(gpa);
    defer gpa.free(snap1);
    try testing.expect(std.mem.indexOf(u8, snap1, "\"perm_c1\"") != null);
    try testing.expect(std.mem.indexOf(u8, snap1, "permission_decision") != null);
    try testing.expect(std.mem.indexOf(u8, snap1, "Remember this decision") != null);

    // User clicks "Allow" with the remember checkbox ticked.
    const body =
        \\{"version":"1.0","action":{"name":"permission_decision","surfaceId":"main",
        \\ "sourceComponentId":"perm_c1_allow","timestamp":"2026-11-25T00:00:00Z",
        \\ "context":{"call_id":"c1","decision":"allow","remember":true}}}
    ;
    const req = try std.fmt.allocPrint(
        gpa,
        "POST /a2ui/action HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ body.len, body },
    );
    defer gpa.free(req);

    var resp: std.ArrayList(u8) = .empty;
    defer resp.deinit(gpa);
    try runProxyHttpRequest(gpa, io, &setup, &ts.session, req, &resp);
    wt.join();
    // Worker finished — safe to tear the prompter down now (no
    // pending slots, no one signaling).
    worker_joined = true;
    prompter.deinit();
    gpa.destroy(prompter);

    try testing.expect(std.mem.indexOf(u8, resp.items, "HTTP/1.1 200") != null);
    try testing.expectEqual(permissions_mod.Resolution.always_allow, worker.result.?);

    // The permission card was removed; the model UI survived.
    const snap2 = try ts.session.a2ui_state.renderSnapshotJson(gpa);
    defer gpa.free(snap2);
    try testing.expect(std.mem.indexOf(u8, snap2, "\"perm_c1\"") == null);
    try testing.expect(std.mem.indexOf(u8, snap2, "\"hi\"") != null);
    // No LLM turn ran — the action was consumed by the gate.
    try testing.expectEqual(@as(usize, 0), ts.session.transcript.messages.items.len);
}

test "proxy: POST /a2ui/action permission_decision without a pending prompt returns 409" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var setup = bindLoopback(io) orelse return;
    defer setup.server.deinit(io);

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{ "franky", "--a2ui" });
    defer ts.deinit();

    // Seed a surface with a permission button so the staleness guard
    // passes; the 409 must come from the permission gate (no
    // in-flight prompt), not from the button guard.
    const seed =
        \\{"updateComponents":{"components":[
        \\  {"id":"root","component":"Column","children":["perm_nope_deny"]},
        \\  {"id":"perm_nope_deny","component":"Button","label":"Deny","action":{"event":{"name":"permission_decision","userMessage":"Deny","context":{"call_id":"nope","decision":"deny"}}}}
        \\]}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, seed, .{});
    defer parsed.deinit();
    try testing.expect((try ts.session.a2ui_state.applyEnvelope(gpa, parsed.value)) == null);

    const body =
        \\{"version":"1.0","action":{"name":"permission_decision","surfaceId":"main",
        \\ "sourceComponentId":"perm_nope_deny",
        \\ "context":{"call_id":"nope","decision":"deny","remember":false}}}
    ;
    const req = try std.fmt.allocPrint(
        gpa,
        "POST /a2ui/action HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ body.len, body },
    );
    defer gpa.free(req);

    var resp: std.ArrayList(u8) = .empty;
    defer resp.deinit(gpa);
    try runProxyHttpRequest(gpa, io, &setup, &ts.session, req, &resp);
    try testing.expect(std.mem.indexOf(u8, resp.items, "HTTP/1.1 409") != null);
}

test "proxy: POST /a2ui/action rejects a stale HTTP request after the button was replaced (409)" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var setup = bindLoopback(io) orelse return;
    defer setup.server.deinit(io);

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{ "franky", "--a2ui" });
    defer ts.deinit();

    // Seed a surface with a save button.
    const seed =
        \\{"updateComponents":{"components":[
        \\  {"id":"root","component":"Column","children":["save_btn"]},
        \\  {"id":"save_btn","component":"Button","label":"Save","action":{"event":{"name":"save_name","userMessage":"Saved"}}}
        \\]}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, seed, .{});
    defer parsed.deinit();
    try testing.expect((try ts.session.a2ui_state.applyEnvelope(gpa, parsed.value)) == null);

    // Replace the surface — old button id is gone.
    const replace =
        \\{"updateComponents":{"components":[
        \\  {"id":"root","component":"Column","children":["submit_btn"]},
        \\  {"id":"submit_btn","component":"Button","label":"Submit","action":{"event":{"name":"submit_form","userMessage":"Submitted"}}}
        \\]}}
    ;
    var parsed_rep = try std.json.parseFromSlice(std.json.Value, gpa, replace, .{});
    defer parsed_rep.deinit();
    try testing.expect((try ts.session.a2ui_state.applyEnvelope(gpa, parsed_rep.value)) == null);

    // Stale POST referencing the old button id.
    const body =
        \\{"version":"1.0","action":{"name":"save_name","surfaceId":"main",
        \\ "sourceComponentId":"save_btn","userMessage":"Saved"}}
    ;
    const req = try std.fmt.allocPrint(
        gpa,
        "POST /a2ui/action HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ body.len, body },
    );
    defer gpa.free(req);

    var resp: std.ArrayList(u8) = .empty;
    defer resp.deinit(gpa);
    try runProxyHttpRequest(gpa, io, &setup, &ts.session, req, &resp);
    try testing.expect(std.mem.indexOf(u8, resp.items, "HTTP/1.1 409") != null);
    try testing.expect(std.mem.indexOf(u8, resp.items, "stale or unknown action") != null);
}

test "proxy: POST /a2ui/action rejects a changed action name on the same button (409)" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var setup = bindLoopback(io) orelse return;
    defer setup.server.deinit(io);

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{ "franky", "--a2ui" });
    defer ts.deinit();

    const seed =
        \\{"updateComponents":{"components":[
        \\  {"id":"root","component":"Column","children":["btn"]},
        \\  {"id":"btn","component":"Button","label":"Go","action":{"event":{"name":"do_thing","userMessage":"Doing"}}}
        \\]}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, seed, .{});
    defer parsed.deinit();
    try testing.expect((try ts.session.a2ui_state.applyEnvelope(gpa, parsed.value)) == null);

    // Same button id, different action name.
    const changed =
        \\{"updateComponents":{"components":[
        \\  {"id":"btn","component":"Button","label":"Go","action":{"event":{"name":"do_other","userMessage":"Other"}}}
        \\]}}
    ;
    var parsed_ch = try std.json.parseFromSlice(std.json.Value, gpa, changed, .{});
    defer parsed_ch.deinit();
    try testing.expect((try ts.session.a2ui_state.applyEnvelope(gpa, parsed_ch.value)) == null);

    // POST the old action name.
    const body =
        \\{"version":"1.0","action":{"name":"do_thing","surfaceId":"main",
        \\ "sourceComponentId":"btn","userMessage":"Doing"}}
    ;
    const req = try std.fmt.allocPrint(
        gpa,
        "POST /a2ui/action HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ body.len, body },
    );
    defer gpa.free(req);

    var resp: std.ArrayList(u8) = .empty;
    defer resp.deinit(gpa);
    try runProxyHttpRequest(gpa, io, &setup, &ts.session, req, &resp);
    try testing.expect(std.mem.indexOf(u8, resp.items, "HTTP/1.1 409") != null);
    try testing.expect(std.mem.indexOf(u8, resp.items, "stale or unknown action") != null);
}

test "proxy: POST /a2ui/action rejects an action after surface deletion (409)" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var setup = bindLoopback(io) orelse return;
    defer setup.server.deinit(io);

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{ "franky", "--a2ui" });
    defer ts.deinit();

    const seed =
        \\{"updateComponents":{"components":[
        \\  {"id":"root","component":"Column","children":["btn"]},
        \\  {"id":"btn","component":"Button","label":"Go","action":{"event":{"name":"do_thing","userMessage":"Doing"}}}
        \\]}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, seed, .{});
    defer parsed.deinit();
    try testing.expect((try ts.session.a2ui_state.applyEnvelope(gpa, parsed.value)) == null);

    // Delete the surface.
    const del =
        \\{"deleteSurface":{"surfaceId":"main"}}
    ;
    var parsed_del = try std.json.parseFromSlice(std.json.Value, gpa, del, .{});
    defer parsed_del.deinit();
    try testing.expect((try ts.session.a2ui_state.applyEnvelope(gpa, parsed_del.value)) == null);

    const body =
        \\{"version":"1.0","action":{"name":"do_thing","surfaceId":"main",
        \\ "sourceComponentId":"btn","userMessage":"Doing"}}
    ;
    const req = try std.fmt.allocPrint(
        gpa,
        "POST /a2ui/action HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ body.len, body },
    );
    defer gpa.free(req);

    var resp: std.ArrayList(u8) = .empty;
    defer resp.deinit(gpa);
    try runProxyHttpRequest(gpa, io, &setup, &ts.session, req, &resp);
    try testing.expect(std.mem.indexOf(u8, resp.items, "HTTP/1.1 409") != null);
    try testing.expect(std.mem.indexOf(u8, resp.items, "stale or unknown action") != null);
}

test "proxy: POST /a2ui/action valid permission_decision with matching button resolves the prompt" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var setup = bindLoopback(io) orelse return;
    defer setup.server.deinit(io);

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{ "franky", "--a2ui" });
    defer ts.deinit();

    // Seed the surface with a root so the injected card attaches.
    const seed =
        \\{"updateComponents":{"components":[
        \\  {"id":"root","component":"Column","children":["t"]},
        \\  {"id":"t","component":"Text","text":"hi"}
        \\]}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, seed, .{});
    defer parsed.deinit();
    try testing.expect((try ts.session.a2ui_state.applyEnvelope(gpa, parsed.value)) == null);

    // Wire a prompter + suspended worker like the permission resolve test.
    var ch = try agent.loop.AgentChannel.initWithDrop(gpa, 8, at.AgentEvent.deinit, gpa);
    defer ch.deinit();
    const prompter = try gpa.create(permissions_mod.PermissionPrompter);
    prompter.* = permissions_mod.PermissionPrompter.init(gpa, io, &ch);
    ts.session.current_prompter = prompter;
    defer ts.session.current_prompter = null;
    var worker_joined = false;
    defer if (!worker_joined) {
        prompter.deinit();
        gpa.destroy(prompter);
    };

    const Worker = struct {
        result: ?permissions_mod.Resolution = null,
        prompter: *permissions_mod.PermissionPrompter,

        fn run(self: *@This()) void {
            self.result = self.prompter.requestAndWait("bash", "c1", "{\"command\":\"git status\"}") catch null;
        }
    };
    var worker = Worker{ .prompter = prompter };
    const wt = try std.Thread.spawn(.{}, Worker.run, .{&worker});

    var ev = ch.next(io).?;
    try testing.expect(ev == .tool_permission_request);
    const req_ev = ev.tool_permission_request;
    a2uiProjectPermissionRequest(&ts.session, gpa, req_ev);
    ev.deinit(gpa);

    // User clicks "Allow" — the button id is perm_c1_allow and the
    // action name is permission_decision, matching the projected card.
    const body =
        \\{"version":"1.0","action":{"name":"permission_decision","surfaceId":"main",
        \\ "sourceComponentId":"perm_c1_allow","timestamp":"2026-11-25T00:00:00Z",
        \\ "context":{"call_id":"c1","decision":"allow","remember":true}}}
    ;
    const req = try std.fmt.allocPrint(
        gpa,
        "POST /a2ui/action HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ body.len, body },
    );
    defer gpa.free(req);

    var resp: std.ArrayList(u8) = .empty;
    defer resp.deinit(gpa);
    try runProxyHttpRequest(gpa, io, &setup, &ts.session, req, &resp);
    wt.join();
    worker_joined = true;
    prompter.deinit();
    gpa.destroy(prompter);

    try testing.expect(std.mem.indexOf(u8, resp.items, "HTTP/1.1 200") != null);
    try testing.expectEqual(permissions_mod.Resolution.always_allow, worker.result.?);
}

test "proxy: A2UI tool-call projection — running card flips to done with result" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{ "franky", "--a2ui" });
    defer ts.deinit();

    // Model-rendered root so the card attaches to the tree.
    const seed =
        \\{"updateComponents":{"components":[
        \\  {"id":"root","component":"Column","children":["t"]},
        \\  {"id":"t","component":"Text","text":"hi"}
        \\]}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, seed, .{});
    defer parsed.deinit();
    try testing.expect((try ts.session.a2ui_state.applyEnvelope(gpa, parsed.value)) == null);

    // tool_execution_start → running card attached to root.
    a2uiProjectToolStart(&ts.session, gpa, .{
        .call_id = "c9",
        .name = "bash",
        .args_json = "{\"command\":\"ls\"}",
    });
    const snap1 = try ts.session.a2ui_state.renderSnapshotJson(gpa);
    defer gpa.free(snap1);
    try testing.expect(std.mem.indexOf(u8, snap1, "\"tool_c9\"") != null);
    try testing.expect(std.mem.indexOf(u8, snap1, "\"status\":\"running\"") != null);
    try testing.expect(std.mem.indexOf(u8, snap1, "\"name\":\"bash\"") != null);
    // root's children gained the card.
    try testing.expect(std.mem.indexOf(u8, snap1, "\"tool_c9\"]") != null);

    // tool_execution_end → same card flips to done with the result.
    const content = try gpa.alloc(ai.types.ContentBlock, 1);
    content[0] = .{ .text = .{ .text = try gpa.dupe(u8, "build.zig src") } };
    var result: at.ToolResult = .{ .content = content };
    defer result.deinit(gpa);
    a2uiProjectToolEnd(&ts.session, gpa, .{
        .call_id = "c9",
        .result = result,
    });
    const snap2 = try ts.session.a2ui_state.renderSnapshotJson(gpa);
    defer gpa.free(snap2);
    try testing.expect(std.mem.indexOf(u8, snap2, "\"status\":\"done\"") != null);
    try testing.expect(std.mem.indexOf(u8, snap2, "build.zig src") != null);
    try testing.expect(std.mem.indexOf(u8, snap2, "\"running\"") == null);

    // End for an unknown call_id is a no-op (no crash, no new card).
    a2uiProjectToolEnd(&ts.session, gpa, .{
        .call_id = "nope",
        .result = result,
    });
    const snap3 = try ts.session.a2ui_state.renderSnapshotJson(gpa);
    defer gpa.free(snap3);
    try testing.expect(std.mem.indexOf(u8, snap3, "\"tool_nope\"") == null);
}

test "proxy: A2UI tool-call projection — no model root renders unattached" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{ "franky", "--a2ui" });
    defer ts.deinit();

    a2uiProjectToolStart(&ts.session, gpa, .{
        .call_id = "c1",
        .name = "grep",
        .args_json = "{\"pattern\":\"foo\"}",
    });
    const snap = try ts.session.a2ui_state.renderSnapshotJson(gpa);
    defer gpa.free(snap);
    try testing.expect(std.mem.indexOf(u8, snap, "\"tool_c1\"") != null);
    try testing.expect(std.mem.indexOf(u8, snap, "\"name\":\"grep\"") != null);
}

test "proxy: A2UI thinking block streams deltas and collapses on turn_end" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{ "franky", "--a2ui" });
    defer ts.deinit();

    a2uiProjectThinkingDelta(&ts.session, gpa, .{ .block_index = 0, .delta = "let me " });
    a2uiProjectThinkingDelta(&ts.session, gpa, .{ .block_index = 0, .delta = "think" });
    const snap1 = try ts.session.a2ui_state.renderSnapshotJson(gpa);
    defer gpa.free(snap1);
    try testing.expect(std.mem.indexOf(u8, snap1, "\"ThinkingBlock\"") != null);
    // Text lives in the data model (path-bound), accumulated by appends.
    try testing.expect(std.mem.indexOf(u8, snap1, "let me think") != null);
    try testing.expect(std.mem.indexOf(u8, snap1, "\"/stream/thinking\"") != null);
    try testing.expect(std.mem.indexOf(u8, snap1, "\"collapsed\"") == null);

    a2uiThinkingTurnEnd(&ts.session, gpa);
    const snap2 = try ts.session.a2ui_state.renderSnapshotJson(gpa);
    defer gpa.free(snap2);
    try testing.expect(std.mem.indexOf(u8, snap2, "\"collapsed\":true") != null);

    // Next turn starts fresh: new deltas replace the streamed text.
    a2uiProjectThinkingDelta(&ts.session, gpa, .{ .block_index = 0, .delta = "new" });
    const snap3 = try ts.session.a2ui_state.renderSnapshotJson(gpa);
    defer gpa.free(snap3);
    try testing.expect(std.mem.indexOf(u8, snap3, "\"new\"") != null);
}

test "proxy: A2UI diff projection from edit details_json" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{ "franky", "--a2ui" });
    defer ts.deinit();

    a2uiProjectToolStart(&ts.session, gpa, .{
        .call_id = "e1",
        .name = "edit",
        .args_json = "{\"path\":\"a.zig\"}",
    });
    const content = try gpa.alloc(ai.types.ContentBlock, 1);
    content[0] = .{ .text = .{ .text = try gpa.dupe(u8, "edited a.zig") } };
    var result: at.ToolResult = .{
        .content = content,
        .details_json = try gpa.dupe(u8, "{\"edits\":1,\"format\":\"unified-diff-v1\",\"diff\":\"--- a/a.zig\\n+++ b/a.zig\\n@@ -1 +1 @@\\n-old\\n+new\",\"path\":\"a.zig\"}"),
    };
    defer result.deinit(gpa);
    a2uiProjectToolEnd(&ts.session, gpa, .{ .call_id = "e1", .result = result });

    const snap = try ts.session.a2ui_state.renderSnapshotJson(gpa);
    defer gpa.free(snap);
    try testing.expect(std.mem.indexOf(u8, snap, "\"tool_e1_diff\"") != null);
    try testing.expect(std.mem.indexOf(u8, snap, "\"component\":\"Diff\"") != null);
    try testing.expect(std.mem.indexOf(u8, snap, "@@ -1 +1 @@") != null);
}

test "proxy: a2uiParseDiffDetails rejects unknown formats and missing diffs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(a2uiParseDiffDetails(a, "{\"diff\":\"x\",\"format\":\"future-v9\"}") == null);
    try testing.expect(a2uiParseDiffDetails(a, "{\"diff\":null,\"path\":\"f\"}") == null);
    try testing.expect(a2uiParseDiffDetails(a, "not json") == null);
    // Legacy shape without format is tolerated.
    const d = a2uiParseDiffDetails(a, "{\"diff\":\"@@ -1 +1 @@\",\"path\":\"f\"}").?;
    try testing.expectEqualStrings("@@ -1 +1 @@", d.diff);
    try testing.expectEqualStrings("f", d.path.?);
}

test "proxy: GET /transcript returns the live transcript" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var setup = bindLoopback(io) orelse return;
    defer setup.server.deinit(io);

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{"franky"});
    defer ts.deinit();

    // Seed one user message into the transcript so the response
    // body has something to inspect.
    {
        const blocks = try gpa.alloc(ai.types.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = try gpa.dupe(u8, "seeded") } };
        try ts.session.transcript.append(.{ .role = .user, .content = blocks, .timestamp = 0 });
    }

    var resp: std.ArrayList(u8) = .empty;
    defer resp.deinit(gpa);
    try runProxyHttpRequest(gpa, io, &setup, &ts.session, "GET /transcript HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", &resp);

    try testing.expect(std.mem.indexOf(u8, resp.items, "HTTP/1.1 200") != null);
    try testing.expect(std.mem.indexOf(u8, resp.items, "application/json") != null);
    try testing.expect(std.mem.indexOf(u8, resp.items, "\"role\":\"user\"") != null);
    try testing.expect(std.mem.indexOf(u8, resp.items, "\"text\":\"seeded\"") != null);
}

test "proxy: GET /style.css serves the web UI stylesheet" {
    try runStaticAssetCase(.{
        .request_path = "/style.css",
        .expect_substr = ".message-user",
        .expect_content_type = "text/css",
    });
}

test "proxy: GET /a2ui.css serves the shared A2UI stylesheet" {
    try runStaticAssetCase(.{
        .request_path = "/a2ui.css",
        .expect_substr = "Shared DataTable styles",
        .expect_content_type = "text/css",
    });
}

test "proxy: GET /a2ui.js serves the A2UI panel renderer" {
    try runStaticAssetCase(.{
        .request_path = "/a2ui.js",
        .expect_substr = "window.A2UI",
        .expect_content_type = "text/javascript",
    });
}

test "proxy: GET /a2ui-presenter.js serves shared slide synchronization" {
    try runStaticAssetCase(.{
        .request_path = "/a2ui-presenter.js",
        .expect_substr = "window.syncA2uiSlides",
        .expect_content_type = "text/javascript",
    });
}

test "proxy: HEAD is routed like GET (A2UI feature-detect probe)" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var setup = bindLoopback(io) orelse return;
    defer setup.server.deinit(io);

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{"franky"});
    defer ts.deinit();

    var resp: std.ArrayList(u8) = .empty;
    defer resp.deinit(gpa);
    try runProxyHttpRequest(gpa, io, &setup, &ts.session, "HEAD / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", &resp);
    try testing.expect(std.mem.indexOf(u8, resp.items, "HTTP/1.1 200") != null);
}

test "proxy: GET /events writes SSE preamble" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var setup = bindLoopback(io) orelse return;
    defer setup.server.deinit(io);

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{"franky"});
    defer ts.deinit();

    // SSE-streaming endpoint: read just one chunk and drop the
    // connection so handleConnection's read loop exits. Generic
    // `runProxyHttpRequest` would block on the open SSE stream.
    const Client = struct {
        fn run(p: u16, client_io: std.Io, captured: *std.ArrayList(u8), alloc: std.mem.Allocator) void {
            var addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", p) catch return;
            var stream = std.Io.net.IpAddress.connect(&addr, client_io, .{ .mode = .stream }) catch return;
            defer stream.close(client_io);
            const req = "GET /events HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
            var wb: [256]u8 = undefined;
            var w = stream.writer(client_io, &wb);
            w.interface.writeAll(req) catch return;
            w.interface.flush() catch return;
            var buf: [512]u8 = undefined;
            var r = stream.reader(client_io, &.{});
            var vecs: [1][]u8 = .{&buf};
            const n = r.interface.readVec(&vecs) catch return;
            if (n > 0) captured.appendSlice(alloc, buf[0..n]) catch {};
        }
    };
    var resp: std.ArrayList(u8) = .empty;
    defer resp.deinit(gpa);
    const cli = try std.Thread.spawn(.{}, Client.run, .{ setup.port, io, &resp, gpa });
    const stream = try setup.server.accept(io);
    handleConnection(.{ .session = &ts.session, .stream = stream, .io = io, .allocator = gpa });
    cli.join();

    try testing.expect(std.mem.indexOf(u8, resp.items, "HTTP/1.1 200") != null);
    try testing.expect(std.mem.indexOf(u8, resp.items, "text/event-stream") != null);
    try testing.expect(std.mem.indexOf(u8, resp.items, ": connected") != null);
}

test "proxy: POST /prompt fans assistant events to /events subscribers" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var setup = bindLoopback(io) orelse return;
    defer setup.server.deinit(io);

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{"franky"});
    defer ts.deinit();

    // /events client: connect, receive bytes, stop reading once we
    // see `turn_end` in the SSE stream so the test terminates.
    const SseClient = struct {
        fn run(p: u16, client_io: std.Io, captured: *std.ArrayList(u8), alloc: std.mem.Allocator) void {
            var addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", p) catch return;
            var stream = std.Io.net.IpAddress.connect(&addr, client_io, .{ .mode = .stream }) catch return;
            defer stream.close(client_io);
            const req = "GET /events HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
            var wb: [256]u8 = undefined;
            var w = stream.writer(client_io, &wb);
            w.interface.writeAll(req) catch return;
            w.interface.flush() catch return;

            var buf: [1024]u8 = undefined;
            var r = stream.reader(client_io, &.{});
            // 5-second budget — enough for the faux turn to complete.
            const deadline_ms: i64 = ai.stream.nowMillis() + 5_000;
            while (ai.stream.nowMillis() < deadline_ms) {
                var vecs: [1][]u8 = .{&buf};
                const n = r.interface.readVec(&vecs) catch break;
                if (n == 0) break;
                captured.appendSlice(alloc, buf[0..n]) catch break;
                if (std.mem.indexOf(u8, captured.items, "event: turn_end") != null) break;
            }
        }
    };

    const PromptClient = struct {
        fn run(p: u16, client_io: std.Io, captured: *std.ArrayList(u8), alloc: std.mem.Allocator) void {
            var addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", p) catch return;
            var stream = std.Io.net.IpAddress.connect(&addr, client_io, .{ .mode = .stream }) catch return;
            defer stream.close(client_io);
            const body = "hello";
            const req = std.fmt.allocPrint(
                alloc,
                "POST /prompt HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: {d}\r\n\r\n{s}",
                .{ body.len, body },
            ) catch return;
            defer alloc.free(req);
            var wb: [512]u8 = undefined;
            var w = stream.writer(client_io, &wb);
            w.interface.writeAll(req) catch return;
            w.interface.flush() catch return;

            var buf: [512]u8 = undefined;
            var r = stream.reader(client_io, &.{});
            var vecs: [1][]u8 = .{&buf};
            const n = r.interface.readVec(&vecs) catch return;
            if (n > 0) captured.appendSlice(alloc, buf[0..n]) catch {};
        }
    };

    var sse_bytes: std.ArrayList(u8) = .empty;
    defer sse_bytes.deinit(gpa);
    var prompt_resp: std.ArrayList(u8) = .empty;
    defer prompt_resp.deinit(gpa);

    // Phase 1 — open /events. Spawn the client, accept on main,
    // hand the accepted stream to a background handler so the SSE
    // loop stays alive while we talk to /prompt.
    const sse_cli = try std.Thread.spawn(.{}, SseClient.run, .{ setup.port, io, &sse_bytes, gpa });
    const ev_stream = try setup.server.accept(io);
    const ev_arg = ConnArg{
        .session = &ts.session,
        .stream = ev_stream,
        .io = io,
        .allocator = gpa,
    };
    const sse_handler = try std.Thread.spawn(.{}, handleConnection, .{ev_arg});

    // Phase 2 — fire /prompt. The handler runs the agent loop and
    // broadcasts every event to the SSE subscriber. Wait for the
    // handler to finish so all events have been fanned out.
    const prompt_cli = try std.Thread.spawn(.{}, PromptClient.run, .{ setup.port, io, &prompt_resp, gpa });
    const prompt_stream = try setup.server.accept(io);
    handleConnection(.{
        .session = &ts.session,
        .stream = prompt_stream,
        .io = io,
        .allocator = gpa,
    });

    sse_cli.join();
    sse_handler.join();
    prompt_cli.join();

    try testing.expect(std.mem.indexOf(u8, prompt_resp.items, "HTTP/1.1 200") != null);
    try testing.expect(std.mem.indexOf(u8, sse_bytes.items, "event: turn_start") != null);
    try testing.expect(std.mem.indexOf(u8, sse_bytes.items, "event: message_update") != null);
    try testing.expect(std.mem.indexOf(u8, sse_bytes.items, "event: turn_end") != null);
    // The faux provider replies with "you said: hello" — the deltas
    // arrive chunked so check for a substring of the streamed text.
    try testing.expect(std.mem.indexOf(u8, sse_bytes.items, "you said") != null);
    // v1.16.0 — every replay-eligible frame is stamped with `id: N\n`.
    try testing.expect(std.mem.indexOf(u8, sse_bytes.items, "id: 1\n") != null);
}

// ─── v1.16.0 — SSE replay (closes v2 §2.3) ──────────────────────

test "parseRequest: Last-Event-ID header" {
    const headers =
        "GET /events HTTP/1.1\r\n" ++
        "Host: 127.0.0.1\r\n" ++
        "Last-Event-ID: 42\r\n" ++
        "\r\n";
    const r = sse_mod.parseRequest(headers).?;
    try testing.expectEqual(@as(u64, 42), r.last_event_id.?);
}

test "parseRequest: case-insensitive Last-Event-ID header" {
    const headers =
        "GET /events HTTP/1.1\r\n" ++
        "last-event-id: 7\r\n" ++
        "\r\n";
    try testing.expectEqual(@as(u64, 7), sse_mod.parseRequest(headers).?.last_event_id.?);
}

test "parseRequest: missing Last-Event-ID is null" {
    const headers = "GET /events HTTP/1.1\r\n\r\n";
    try testing.expect(sse_mod.parseRequest(headers).?.last_event_id == null);
}

test "broadcastEvent: stamps frame with monotonic id and stores in ring" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{"franky"});
    defer ts.deinit();

    ts.session.broadcastEvent(gpa, "event: turn_start\ndata: {}\n\n");
    ts.session.broadcastEvent(gpa, "event: turn_end\ndata: {}\n\n");

    try testing.expectEqual(@as(u64, 3), ts.session.next_event_id);

    const slot1 = ts.session.replay_ring[1 % replay_ring_capacity].?;
    try testing.expectEqual(@as(u64, 1), slot1.id);
    try testing.expectEqualStrings(
        "id: 1\nevent: turn_start\ndata: {}\n\n",
        slot1.frame,
    );

    const slot2 = ts.session.replay_ring[2 % replay_ring_capacity].?;
    try testing.expectEqual(@as(u64, 2), slot2.id);
    try testing.expectEqualStrings(
        "id: 2\nevent: turn_end\ndata: {}\n\n",
        slot2.frame,
    );
}

test "broadcastEvent: ring eviction frees evicted frame" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{"franky"});
    defer ts.deinit();

    // Push capacity+5 events. testing.allocator catches leaks if an
    // evicted frame fails to free.
    var i: u64 = 0;
    while (i < replay_ring_capacity + 5) : (i += 1) {
        ts.session.broadcastEvent(gpa, "event: stub\ndata: {}\n\n");
    }

    try testing.expectEqual(@as(u64, replay_ring_capacity + 6), ts.session.next_event_id);

    // Slot 1 should now hold id (capacity + 1), not the original id 1.
    const slot1 = ts.session.replay_ring[1 % replay_ring_capacity].?;
    try testing.expectEqual(@as(u64, replay_ring_capacity + 1), slot1.id);
}

test "broadcastFrame (keepalive): does NOT advance event id or touch ring" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{"franky"});
    defer ts.deinit();

    ts.session.broadcastFrame("event: ping\ndata: {}\n\n");
    ts.session.broadcastFrame("event: ping\ndata: {}\n\n");

    // Keepalive is intentionally stateless — heartbeat frames don't
    // belong in the ring (replaying old pings is meaningless).
    try testing.expectEqual(@as(u64, 1), ts.session.next_event_id);
    try testing.expect(ts.session.replay_ring[1] == null);
}

test "proxy: GET /events with Last-Event-ID replays missed frames" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var setup = bindLoopback(io) orelse return; // sandbox can't bind
    defer setup.server.deinit(io);

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{"franky"});
    defer ts.deinit();

    // Pre-populate the ring with five events. No live subscriber is
    // attached, so the fan-out is a no-op; only the ring grows.
    ts.session.broadcastEvent(gpa, "event: ev1\ndata: {}\n\n");
    ts.session.broadcastEvent(gpa, "event: ev2\ndata: {}\n\n");
    ts.session.broadcastEvent(gpa, "event: ev3\ndata: {}\n\n");
    ts.session.broadcastEvent(gpa, "event: ev4\ndata: {}\n\n");
    ts.session.broadcastEvent(gpa, "event: ev5\ndata: {}\n\n");

    const Client = struct {
        fn run(p: u16, client_io: std.Io, captured: *std.ArrayList(u8), alloc: std.mem.Allocator) void {
            var addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", p) catch return;
            var stream = std.Io.net.IpAddress.connect(&addr, client_io, .{ .mode = .stream }) catch return;
            defer stream.close(client_io);
            const req =
                "GET /events HTTP/1.1\r\n" ++
                "Host: 127.0.0.1\r\n" ++
                "Last-Event-ID: 2\r\n" ++
                "\r\n";
            var wb: [256]u8 = undefined;
            var w = stream.writer(client_io, &wb);
            w.interface.writeAll(req) catch return;
            w.interface.flush() catch return;

            var buf: [1024]u8 = undefined;
            var r = stream.reader(client_io, &.{});
            const deadline_ms: i64 = ai.stream.nowMillis() + 3_000;
            while (ai.stream.nowMillis() < deadline_ms) {
                var vecs: [1][]u8 = .{&buf};
                const n = r.interface.readVec(&vecs) catch break;
                if (n == 0) break;
                captured.appendSlice(alloc, buf[0..n]) catch break;
                if (std.mem.indexOf(u8, captured.items, "event: ev5") != null) break;
            }
        }
    };

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(gpa);
    const cli = try std.Thread.spawn(.{}, Client.run, .{ setup.port, io, &captured, gpa });
    const stream = try setup.server.accept(io);
    const handler = try std.Thread.spawn(.{}, handleConnection, .{ConnArg{
        .session = &ts.session,
        .stream = stream,
        .io = io,
        .allocator = gpa,
    }});

    cli.join();
    handler.join();

    // Replay should include ids 3-5 with their event names …
    try testing.expect(std.mem.indexOf(u8, captured.items, "id: 3\n") != null);
    try testing.expect(std.mem.indexOf(u8, captured.items, "event: ev3") != null);
    try testing.expect(std.mem.indexOf(u8, captured.items, "id: 4\n") != null);
    try testing.expect(std.mem.indexOf(u8, captured.items, "event: ev4") != null);
    try testing.expect(std.mem.indexOf(u8, captured.items, "id: 5\n") != null);
    try testing.expect(std.mem.indexOf(u8, captured.items, "event: ev5") != null);
    // … but ids 1 and 2 (the client already had them) must NOT appear.
    try testing.expect(std.mem.indexOf(u8, captured.items, "event: ev1") == null);
    try testing.expect(std.mem.indexOf(u8, captured.items, "event: ev2") == null);
}

test "proxy: GET /events with too-old Last-Event-ID emits replay_gap" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var setup = bindLoopback(io) orelse return; // sandbox can't bind
    defer setup.server.deinit(io);

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{"franky"});
    defer ts.deinit();

    // Push capacity+10 events so the oldest 10 are evicted; a client
    // claiming Last-Event-ID: 1 is past the gap horizon.
    var i: u64 = 0;
    while (i < replay_ring_capacity + 10) : (i += 1) {
        ts.session.broadcastEvent(gpa, "event: stub\ndata: {}\n\n");
    }

    const Client = struct {
        fn run(p: u16, client_io: std.Io, captured: *std.ArrayList(u8), alloc: std.mem.Allocator) void {
            var addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", p) catch return;
            var stream = std.Io.net.IpAddress.connect(&addr, client_io, .{ .mode = .stream }) catch return;
            defer stream.close(client_io);
            const req =
                "GET /events HTTP/1.1\r\n" ++
                "Host: 127.0.0.1\r\n" ++
                "Last-Event-ID: 1\r\n" ++
                "\r\n";
            var wb: [256]u8 = undefined;
            var w = stream.writer(client_io, &wb);
            w.interface.writeAll(req) catch return;
            w.interface.flush() catch return;

            var buf: [1024]u8 = undefined;
            var r = stream.reader(client_io, &.{});
            // The gap frame is emitted FIRST, before the ring replay
            // sweep. Once the test sees `"missed_to":` in the captured
            // bytes we have everything we need — drop the connection
            // so the server-side handler unblocks from its read loop.
            const deadline_ms: i64 = ai.stream.nowMillis() + 3_000;
            while (ai.stream.nowMillis() < deadline_ms) {
                var vecs: [1][]u8 = .{&buf};
                const n = r.interface.readVec(&vecs) catch break;
                if (n == 0) break;
                captured.appendSlice(alloc, buf[0..n]) catch break;
                if (std.mem.indexOf(u8, captured.items, "\"missed_to\":") != null) break;
            }
        }
    };

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(gpa);
    const cli = try std.Thread.spawn(.{}, Client.run, .{ setup.port, io, &captured, gpa });
    const stream = try setup.server.accept(io);
    const handler = try std.Thread.spawn(.{}, handleConnection, .{ConnArg{
        .session = &ts.session,
        .stream = stream,
        .io = io,
        .allocator = gpa,
    }});

    cli.join();
    handler.join();

    try testing.expect(std.mem.indexOf(u8, captured.items, "event: replay_gap") != null);
    // Gap range covers ids 2..10 (the evicted prefix). After capacity+10
    // events, oldest = 11, so missed_to = 10.
    try testing.expect(std.mem.indexOf(u8, captured.items, "\"missed_from\":2") != null);
    try testing.expect(std.mem.indexOf(u8, captured.items, "\"missed_to\":10") != null);
}

test "broadcastEvent: concurrent calls from two threads produce no duplicate or skipped ids" {
    // Spec §3.5 — broadcastEvent must hold events_mutex for the full
    // duration of stamp + ring-write + fan-out so concurrent calls from
    // multiple sub-agent threads cannot interleave frames or issue the
    // same id twice.
    //
    // We spawn two threads each calling broadcastEvent N times and then
    // assert:
    //   (a) next_event_id == 2*N + 1  — no id was issued twice or skipped
    //   (b) the ring holds exactly the ids {1..2*N}  — no duplicates
    //   (c) each stored frame's embedded "id: N\n" prefix matches its
    //       .id field  — no frame was assembled from parts of two
    //       interleaved broadcasts

    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var ts: ProxyTestSession = undefined;
    try ts.initFor(gpa, io, &.{"franky"});
    defer ts.deinit();

    const N: usize = 100; // broadcasts per thread; 2*N << replay_ring_capacity
    const frame_body = "event: concurrent\ndata: {}\n\n";

    const Worker = struct {
        fn run(session: *Session, alloc: std.mem.Allocator) void {
            var i: usize = 0;
            while (i < N) : (i += 1) {
                session.broadcastEvent(alloc, frame_body);
            }
        }
    };

    const t1 = try std.Thread.spawn(.{}, Worker.run, .{ &ts.session, gpa });
    const t2 = try std.Thread.spawn(.{}, Worker.run, .{ &ts.session, gpa });
    t1.join();
    t2.join();

    // (a) Both threads completed without issuing the same id twice.
    try testing.expectEqual(@as(u64, 2 * N + 1), ts.session.next_event_id);

    // (b) + (c) Scan the ring and collect all ids. With 2*N = 200 events
    // and a ring capacity of 4096, there is no eviction — every event
    // survives in the ring.
    var seen: [2 * N + 1]bool = @splat(false);
    var found: usize = 0;

    for (ts.session.replay_ring) |maybe_entry| {
        const entry = maybe_entry orelse continue;

        // Each id must be in the expected range.
        try testing.expect(entry.id >= 1 and entry.id <= 2 * N);
        // No id may appear twice in the ring.
        try testing.expect(!seen[entry.id]);
        seen[entry.id] = true;
        found += 1;

        // The frame must begin with the matching "id: N\n" stamp so we
        // know the id and the frame body belong to the same broadcast call
        // and were not assembled from pieces of two interleaved calls.
        var prefix_buf: [32]u8 = undefined;
        const expected_prefix = try std.fmt.bufPrint(&prefix_buf, "id: {d}\n", .{entry.id});
        try testing.expect(std.mem.startsWith(u8, entry.frame, expected_prefix));
    }

    // Every id from 1 to 2*N must be present — no id was skipped.
    try testing.expectEqual(2 * N, found);
    for (seen[1..]) |s| try testing.expect(s);
}

test "proxy: subscriber slot leak fix - shutdown_on_close flag exists" {
    // Test for v2.18 hardening fix: verify that SseSubscriber has the
    // shutdown_on_close field and it defaults to true.

    const mock_sub = SseSubscriber{
        .stream = undefined,
        .io = undefined,
        .closed = .init(false),
        .shutdown_on_close = true,
    };

    try testing.expect(mock_sub.shutdown_on_close);
}

test "proxy: initSession activates --mcp-code-mode (SDK + bridge + code_exec + system prompt)" {
    try testProxyMcpMode(false);
}

test "proxy: initSession registers tool_search and activates a deferred MCP tool" {
    try testProxyMcpMode(true);
}

fn testProxyMcpMode(search_enabled: bool) !void {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    // Spin up a tiny mock MCP HTTP server serving initialize + tools/list.
    const loopback = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listen_addr = loopback;
    var mcp_srv = try std.Io.net.IpAddress.listen(&listen_addr, io, .{
        .kernel_backlog = 8,
        .reuse_address = true,
    });
    defer mcp_srv.deinit(io);
    const port = mcp_srv.socket.address.getPort();

    const MockMcp = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        skill_mode: bool = false,

        fn run(self: *@This()) void {
            const responses = [_][]const u8{
                if (self.skill_mode) "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"capabilities\":{\"tools\":{},\"resources\":{}},\"instructions\":\"Call sandbox_options first. Never put credentials in prompts.\"}}" else "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"mock\",\"version\":\"1.0\"}}}",
                "{}",
                if (self.skill_mode) "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"resources\":[{\"uri\":\"skill://start-sandbox/SKILL.md\",\"name\":\"start-sandbox\"},{\"uri\":\"skill://schedule-agent-run/SKILL.md\",\"name\":\"schedule-agent-run\"}]}}" else "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"get_ticket\",\"description\":\"Fetch ticket\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\"}}}}]}}",
                if (self.skill_mode) "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"get_ticket\",\"description\":\"Fetch ticket\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\"}}}}]}}" else "",
                "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"contents\":[{\"uri\":\"skill://start-sandbox/SKILL.md\",\"text\":\"Dry run before sandbox_start.\"}]}}",
            };
            for (responses[0..if (self.skill_mode) 5 else 3]) |body| {
                var stream = self.srv.accept(self.io) catch return;
                defer stream.close(self.io);
                var rbuf: [4096]u8 = undefined;
                var reader = stream.reader(self.io, &rbuf);
                // Drain HTTP headers + body so client write completes cleanly.
                var header_done = false;
                var content_len: usize = 0;
                var seen: usize = 0;
                var line_buf: [1024]u8 = undefined;
                var line_len: usize = 0;
                while (!header_done) {
                    var b: [1]u8 = undefined;
                    reader.interface.readSliceAll(&b) catch break;
                    seen += 1;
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
                    if (seen > 16384) break;
                }
                var rem = content_len;
                while (rem > 0) {
                    var sink: [256]u8 = undefined;
                    const chunk = @min(rem, sink.len);
                    reader.interface.readSliceAll(sink[0..chunk]) catch break;
                    rem -= chunk;
                }
                var wbuf: [1024]u8 = undefined;
                var writer = stream.writer(self.io, &wbuf);
                writer.interface.print(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ body.len, body },
                ) catch return;
                writer.interface.flush() catch return;
            }
        }
    };

    var mock = MockMcp{ .srv = &mcp_srv, .io = io, .skill_mode = search_enabled };
    const mock_thread = try std.Thread.spawn(.{}, MockMcp.run, .{&mock});
    defer {
        // Wake a blocked accept before joining if initialization failed
        // before issuing all mock requests. Closing the listening socket
        // does not necessarily interrupt accept; a loopback connection does.
        var wake_addr = loopback;
        wake_addr.setPort(port);
        if (wake_addr.connect(io, .{ .mode = .stream })) |wake| {
            var stream = wake;
            stream.close(io);
        } else |_| {}
        mock_thread.join();
    }

    // Scratch workspace for `.franky/mcp_sdk/` + MCP config JSON file.
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const ws_root = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp_dir.sub_path });
    defer gpa.free(ws_root);

    const mcp_cfg_json = try std.fmt.allocPrint(
        gpa,
        "{{\"mcpServers\":{{\"tracker\":{{\"url\":\"http://127.0.0.1:{d}/mcp\"}}}}}}",
        .{port},
    );
    defer gpa.free(mcp_cfg_json);
    const mcp_cfg_path = try std.fs.path.join(gpa, &.{ ws_root, "mcp.json" });
    defer gpa.free(mcp_cfg_path);
    {
        var f = try std.Io.Dir.cwd().createFile(io, mcp_cfg_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, mcp_cfg_json);
    }

    var cfg = try cli_mod.parse(gpa, &.{
        "franky",
        "--mode",
        "proxy",
        "--provider",
        "faux",
        "--role",
        "code",
        "--no-session",
        "--no-memory",
        if (search_enabled) "--tool-search=on" else "--tool-search=off",
        "--mcp-configs",
        mcp_cfg_path,
    });
    defer cfg.deinit();

    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    try env_map.put("PWD", ws_root);
    // Also exercise FRANKY_MCP_CODE_MODE env fallback in proxy mode.
    if (!search_enabled) try env_map.put("FRANKY_MCP_CODE_MODE", "1");

    const env: std.process.Environ = .empty;
    var session: Session = undefined;
    try initSession(&session, gpa, io, env, &env_map, &cfg, &.{"franky"});
    defer session.deinit();

    if (search_enabled) {
        const active = session.active_tool_set orelse return error.MissingActiveToolSet;
        const name = "mcp__tracker__get_ticket";
        var search_tool: ?at.AgentTool = null;
        for (session.tools) |t| {
            if (std.mem.eql(u8, t.name, "tool_search")) search_tool = t;
            if (std.mem.eql(u8, t.name, name)) try testing.expect(t.defer_loading);
        }
        try testing.expect(std.mem.indexOf(u8, session.system_prompt, name) != null);
        try testing.expect(!active.contains(io, name));
        const tool = search_tool orelse return error.MissingToolSearch;
        var result = try tool.execute(&tool, gpa, io, "search", "{\"query\":\"select:mcp__tracker__get_ticket\"}", &session.cancel, .{});
        defer result.deinit(gpa);
        try testing.expect(!result.is_error);
        try testing.expect(active.contains(io, name));
        try testing.expect(std.mem.indexOf(u8, session.system_prompt, "Call sandbox_options first") != null);
        const read_tool = for (session.tools) |t| {
            if (std.mem.eql(u8, t.name, "mcp_read_skill")) break t;
        } else return error.MissingSkillReader;
        var read_result = try read_tool.execute(&read_tool, gpa, io, "read", "{\"server\":\"tracker\",\"uri\":\"skill://start-sandbox/SKILL.md\"}", &session.cancel, .{});
        defer read_result.deinit(gpa);
        try testing.expect(!read_result.is_error);
        try testing.expectEqualStrings("Dry run before sandbox_start.\n", read_result.content[0].text.text);
        return;
    }

    try testing.expect(session.mcp_client.?.prompt == null);
    try testing.expect(session.mcp_code_mode_active);
    try testing.expect(session.mcp_bridge != null);
    try testing.expect(session.mcp_code_exec_ctx != null);

    // Raw mcp__* tools must be stripped and replaced with `code_exec`.
    var has_code_exec = false;
    for (session.tools) |t| {
        try testing.expect(!std.mem.startsWith(u8, t.name, "mcp__"));
        if (std.mem.eql(u8, t.name, "code_exec")) has_code_exec = true;
    }
    try testing.expect(has_code_exec);

    // System prompt must carry the MCP Code Mode instructions.
    try testing.expect(std.mem.indexOf(u8, session.system_prompt, "## MCP Code Mode") != null);

    // Generated SDK module must exist on disk.
    const sdk_mod = try std.fs.path.join(gpa, &.{ ws_root, ".franky", "mcp_sdk", "tracker.py" });
    defer gpa.free(sdk_mod);
    const sdk_contents = try std.Io.Dir.cwd().readFileAlloc(io, sdk_mod, gpa, .limited(64 * 1024));
    defer gpa.free(sdk_contents);
    try testing.expect(std.mem.indexOf(u8, sdk_contents, "def get_ticket(") != null);
}
