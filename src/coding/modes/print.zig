//! Print mode — §5.5 of the spec.
//!
//! Non-interactive driver:
//!   - Assistant text streams to stdout.
//!   - Tool-call metadata and session info go to stderr; fatal errors also appear on stdout.
//!   - Exit 0 on normal stop, 1 on agent error, 2 on CLI error.
//!
//! Provider selection: --provider explicitly, otherwise `anthropic` if an
//! API key is available (--api-key or ANTHROPIC_API_KEY), else `faux`.
//!
//! Tool set: read, write, edit, bash, ls, find, grep — all registered by
//! default (the coding-agent baseline per §5.2).
//!
//! Session persistence: on unless --no-session. Written under
//! $FRANKY_HOME/sessions (default ~/.franky/sessions). Resumable with
//! --resume <id>.

const std = @import("std");
const franky = @import("../../root.zig");
const ai = franky.ai;
const agent = franky.agent;
const at = agent.types;
const tools_mod = franky.coding.tools;
const role_mod = franky.coding.role;
const permissions_mod = franky.coding.permissions;
const cli_mod = franky.coding.cli;
const profiles_mod = franky.coding.profiles;
const auth_mod = franky.coding.auth;
const settings_mod = franky.coding.settings;
const models_mod = franky.coding.models;
const compression_mod = franky.coding.compression;
const skills_mod = franky.coding.skills;
const instructions_mod = franky.coding.instructions;
const config_mod = franky.coding.config.resolver;
const session_create = franky.coding.session.create;
const persistence_mod = @import("../session/persistence.zig");
const sse_mod = @import("../sse.zig");
const orchestrator = franky.coding.orchestrator;

/// Default model when the user didn't pass `--model`. Sonnet 4.6 is
/// the current cost/latency sweet spot; Opus 4.6 is reachable via
/// `--model opus` for complex tasks that justify thinking. Aliases
/// are resolved in `resolveModelAlias` below.
pub const default_anthropic_model: []const u8 = "claude-sonnet-4-6";
/// Sonnet 4.6 / Opus 4.6 both ship 1M-token context windows. Haiku 4.5
/// is 200k but the value here is advisory (used for tokenizer sizing,
/// not request shape) so one default across the family is fine.
pub const default_context_window: u32 = 1_000_000;
/// Large enough to fit `--thinking high` (budget 16384) with headroom.
/// Opus 4.6 / Sonnet 4.6 cap at 64k–128k; users can override via
/// `--model` + a future `--max-output` flag when they need the full cap.
pub const default_max_output: u32 = 8192;
pub const default_sse_host: []const u8 = "0.0.0.0";

pub const RunError = error{
    MissingApiKey,
    UnknownProvider,
    ResumeFailed,
    PromptRequired,
} || std.mem.Allocator.Error || std.Io.File.WriteError;

/// Entry point from bin/main.zig. `argv` is the raw argv slice.
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
    environ_map: *std.process.Environ.Map,
    argv: []const []const u8,
) !void {
    // `franky update [--check] [--force] [--repo owner/name]` is a
    // standalone subcommand — it doesn't share the model/session
    // surface that `cli_mod.parse` is built around. Dispatch before
    // any parsing so an out-of-date binary on a sloppy CLI surface
    // can still upgrade itself.
    if (argv.len >= 2 and std.mem.eql(u8, argv[1], "update")) {
        return runUpdate(allocator, io, environ_map, argv[2..]);
    }
    // `franky mcp-oauth-login --mcp-configs f.json <server>` —
    // standalone consent flow that warms the OAuth token cache and
    // exits without starting a session. Documented workaround for
    // proxy/headless hosts where the browser is not on the proxy host.
    if (argv.len >= 2 and std.mem.eql(u8, argv[1], "mcp-oauth-login")) {
        return runMcpOauthLogin(allocator, io, environ_map, argv[2..]);
    }
    var cfg = cli_mod.parse(allocator, argv) catch |e| switch (e) {
        error.MissingValue => return exitWithMessage(io, "missing value for flag; see --help\n", 2),
        error.UnknownMode => return exitWithMessage(io, "unknown --mode value; use print, rpc, or proxy\n", 2),
        error.UnknownOutputFormat => return exitWithMessage(io, "unknown --output-format value; use text or json\n", 2),
        error.InvalidToolSearch => return exitWithMessage(io, "invalid --tool-search value; use on or off\n", 2),
        error.UnknownThinkingLevel => return exitWithMessage(io, "unknown --thinking value; use off|minimal|low|medium|high|xhigh\n", 2),
        else => |err| return err,
    };
    defer cfg.deinit();

    // v1.17.0 — apply --profile <name> right after CLI parse, before
    // help/version short-circuits. Profile values fill in for any
    // CLI flag the user didn't pass; the profile system spec is in
    // franky-spec-v2.md §5.
    if (cfg.profile) |profile_name| {
        profiles_mod.applyProfile(&cfg, io, environ_map, profile_name) catch |e| switch (e) {
            error.ProfileNotFound => {
                const msg = try std.fmt.allocPrint(
                    allocator,
                    "profile '{s}' not found in any settings.json layer\n",
                    .{profile_name},
                );
                defer allocator.free(msg);
                return exitWithMessage(io, msg, 2);
            },
            error.MalformedProfile => return exitWithMessage(io, "malformed profile in settings.json\n", 2),
            error.UnknownMode => return exitWithMessage(io, "profile contains unknown mode\n", 2),
            error.UnknownOutputFormat => return exitWithMessage(io, "profile contains unknown output format\n", 2),
            error.UnknownThinkingLevel => return exitWithMessage(io, "profile contains unknown thinking level\n", 2),
            else => |err| return err,
        };
    }

    if (cfg.show_help) {
        return writeOut(io, cli_mod.usage_text);
    }
    if (cfg.show_version) {
        const msg = try std.fmt.allocPrint(allocator, "franky {s}\n", .{franky.version});
        defer allocator.free(msg);
        return writeOut(io, msg);
    }

    // v1.7.5 — initialize the logger BEFORE mode dispatch so
    // every mode (rpc / proxy / interactive / print) honors
    // `--log-level` / `FRANKY_LOG`. Pre-1.7.5 the init lived
    // inside `runPrint`, which is unreachable for the other
    // modes — every `ai.log.log(...)` call in the proxy /
    // interactive / rpc paths was a silent no-op regardless of
    // the configured level.
    const log_level = resolveLogLevel(&cfg, environ);
    if (resolveLogFileFromMap(&cfg, environ_map)) |path| {
        ai.log.initWithFile(io, log_level, path) catch ai.log.init(io, log_level);
    } else {
        ai.log.init(io, log_level);
    }
    defer ai.log.deinit();

    // v1.19.0 — parse per-scope overrides from --log-level / FRANKY_LOG.
    {
        const spec = cfg.log_level orelse environ.getPosix("FRANKY_LOG");
        if (spec) |s| applyScopeOverrides(s);
    }

    if (cfg.mode == .rpc) {
        const rpc_mode = @import("rpc.zig");
        return rpc_mode.run(allocator, io, environ, environ_map, &cfg);
    }
    if (cfg.mode == .proxy) {
        const proxy_mode = @import("proxy.zig");
        return proxy_mode.run(allocator, io, environ, environ_map, &cfg, argv);
    }
    if (cfg.mode == .worker) {
        const worker_mode = @import("worker.zig");
        return worker_mode.run(allocator, io, environ, environ_map, &cfg, argv);
    }
    if (cfg.prompt.len == 0 and cfg.resume_id == null) {
        return exitWithMessage(io, "no prompt given; try: franky \"hello\"\n", 2);
    }

    try runPrint(allocator, io, environ, environ_map, &cfg);
}

fn runPrint(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
    environ_map: *std.process.Environ.Map,
    cfg: *cli_mod.Config,
) !void {
    var stdout_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buf);

    // v2.22 Phase 2 — use the unified config resolver instead of
    // duplicating the 200-line init inline. All provider resolution,
    // registry setup, workspace, bash/read state, tool filtering,
    // permission store, preset registry, extensions, guardrails,
    // subagent context, settings overlay, and review config block
    // come from the single `config.resolve()` call.
    var resolved = try config_mod.resolve(allocator, io, cfg, environ, environ_map, &.{});
    defer resolved.deinit();

    {
        const auth_scheme: []const u8 = if (resolved.auth_token != null)
            "bearer"
        else if (resolved.api_key != null)
            "x-api-key"
        else
            "none";
        ai.log.log(.info, "cfg", "resolved", "provider={s} model={s} auth={s} thinking={s}", .{
            resolved.provider_name,
            resolved.model_id,
            auth_scheme,
            resolved.thinking_level.toString(),
        });
    }

    // Sandbox warning (mode-specific — no reason to move into resolver).
    {
        const sandbox_active = role_mod.detectSandbox(environ);
        var stderr_buf: [512]u8 = undefined;
        var stderr = std.Io.File.stderr().writer(io, &stderr_buf);
        stderr.interface.print(
            "franky · role={s} · sandbox={s}\n",
            .{ resolved.active_role.toString(), if (sandbox_active) "yes" else "no" },
        ) catch {};
        if (!sandbox_active and (resolved.active_role == .code or resolved.active_role == .full)) {
            stderr.interface.print(
                "⚠ Running outside a sandbox with role={s}. Tool calls execute on the host filesystem.\n  Consider:  zerobox -- franky --role {s} ...   (or --role plan to disable bash)\n",
                .{ resolved.active_role.toString(), resolved.active_role.toString() },
            ) catch {};
        }
        stderr.interface.flush() catch {};
    }

    // Startup warnings (tool install hints, etc).
    {
        var sw_buf: [1024]u8 = undefined;
        var sw = std.Io.File.stderr().writer(io, &sw_buf);
        for (resolved.startup_warnings) |w| {
            sw.interface.print("⚠ {s}\n", .{w}) catch {};
        }
        sw.interface.flush() catch {};
    }

    // ── Session / transcript ───────────────────────────────────────
    var session_state = try SessionState.init(allocator, io, environ, cfg);
    defer session_state.deinit(allocator);
    if (resolved.mcp_bridge) |b| b.ccr_store = session_state.ccr_ctx.store;
    defer if (resolved.mcp_bridge) |b| {
        b.deinitSelf();
        resolved.mcp_bridge = null;
    };

    // v3.0 — wire the session's CCR context (store + stats) into the ccr_retrieve tool
    for (resolved.tools, 0..) |t, i| {
        if (std.mem.eql(u8, t.name, "ccr_retrieve")) {
            const tools_slice: []at.AgentTool = @constCast(resolved.tools);
            tools_slice[i].ctx = @ptrCast(&session_state.ccr_ctx);
        }
    }

    // v3.0 — seed the compression injection context with the resolved
    // config. The store + stats pointers were already wired in
    // `SessionState.init`; the mode driver fills in the config field.
    session_state.compression_ctx.config = resolved.compression;

    if (!cfg.no_session) {
        ai.log.log(.info, "session", "init", "id={s} dir={s}", .{
            session_state.id(),
            session_state.parent_dir orelse "",
        });
    }

    // v1.27.2 + v1.28.0 — once `session_state.parent_dir +
    // session_id` is known, plumb the on-disk session directory
    // into `bash_state` and `subagent_ctx.parent_session_dir`.
    var session_dir_path: ?[]u8 = null;
    defer if (session_dir_path) |p| allocator.free(p);
    var events_dir_path: ?[]u8 = null;
    defer if (events_dir_path) |p| allocator.free(p);
    var offload_dir_path: ?[]u8 = null;
    defer if (offload_dir_path) |p| allocator.free(p);
    if (session_state.parent_dir) |parent| {
        session_dir_path = std.fs.path.join(allocator, &.{ parent, session_state.id() }) catch null;
        if (session_dir_path) |sd| {
            resolved.bash_state.setSessionDir(sd) catch {};
            resolved.subagent_ctx.parent_session_dir = sd;
            // v1.29.0 — `<session>/events` for reducer-state dumps
            // when a turn ends degenerate (clean STOP, zero content).
            events_dir_path = std.fs.path.join(allocator, &.{ sd, "events" }) catch null;
            // v3.0 — `<session>/offloaded-tool-results` for tool-result
            // offloading. The model can `read` these files to recover
            // full tool output after offloading replaced it with a placeholder.
            offload_dir_path = std.fs.path.join(allocator, &.{ sd, "offloaded-tool-results" }) catch null;
        }
    }
    // v0.30.0 — expose session metadata to the bash tool's child env.
    resolved.bash_state.parent_env = environ_map;
    const tfile: ?[]const u8 = if (session_dir_path) |sd|
        std.fs.path.join(allocator, &.{ sd, "transcript.jsonl" }) catch null
    else
        null;
    defer if (tfile) |p| allocator.free(p);
    resolved.bash_state.setSessionMetadata(
        session_state.id(),
        tfile,
        resolved.provider_name,
        resolved.model_id,
        resolved.thinking_level,
    ) catch {};

    // v1.18.0 — per-session log file (opt-in via --log-per-session).
    maybeReinitLoggerForSession(allocator, io, cfg, environ_map, session_state.id());

    // Append the new user prompt (if any — an empty prompt under --resume
    // means "continue with whatever is in the transcript").
    //
    // v3.x — when `--image` / `--image-stdin` are present, attach the
    // images as `.image` content blocks after the text block.
    const has_images = cfg.images.len > 0 or cfg.image_stdin;
    if (cfg.prompt.len > 0 or has_images) {
        const text_block: ?ai.types.ContentBlock = blk: {
            if (cfg.prompt.len == 0) break :blk null;
            const text_owned = try allocator.dupe(u8, cfg.prompt);
            errdefer allocator.free(text_owned);
            break :blk .{ .text = .{ .text = text_owned } };
        };

        var image_blocks: std.ArrayList(ai.types.ContentBlock) = .empty;
        // On error, free each block's owned payload, then the array.
        errdefer {
            for (image_blocks.items) |cb| cb.deinit(allocator);
            if (text_block) |tb| tb.deinit(allocator);
            image_blocks.deinit(allocator);
        }
        if (has_images) {
            const max_bytes = resolveMaxImageBytes(allocator, io, environ);
            try loadImageBlocks(allocator, io, cfg, max_bytes, &image_blocks);
        }

        const total = (if (text_block != null) @as(usize, 1) else 0) + image_blocks.items.len;
        const content = try allocator.alloc(ai.types.ContentBlock, total);
        var wi: usize = 0;
        if (text_block) |tb| {
            content[wi] = tb;
            wi += 1;
        }
        for (image_blocks.items) |ib| {
            content[wi] = ib;
            wi += 1;
        }
        // Ownership of content blocks transfers to the transcript on success.
        try session_state.transcript.append(.{
            .role = .user,
            .content = content,
            .timestamp = ai.stream.nowMillis(),
        });
        // Prevent the errdefer from double-freeing — ownership transferred.
        image_blocks.clearRetainingCapacity();
    }

    const agent_started_ms = ai.stream.nowMillis();

    // ── Agent loop ─────────────────────────────────────────────────
    // v3.2 — recall memory context (L1) from previous sessions
    // before building the system prompt. The recalled block is injected
    // between the memory-tools hint and any appended user prompt.
    //
    // Degraded mode: when memory is enabled but the store failed to open
    // (memory_state == null), flip cfg.memory_enabled off so the system
    // prompt's Memory Tools hint is suppressed — otherwise the LLM would
    // see the hint but have no tools to call.
    var memory_context: ?[]u8 = null;
    defer if (memory_context) |mc| allocator.free(mc);
    if (resolved.memory_state) |ms| {
        memory_context = ms.buildContextBlock(cfg.prompt) catch |err| blk: {
            ai.log.log(.warn, "memory", "recall_failed", "err={s}", .{@errorName(err)});
            break :blk null;
        };
    } else if (cfg.memory_enabled) {
        cfg.memory_enabled = false;
    }
    var base_prompt = try buildSystemPromptIo(allocator, io, environ, environ_map, cfg, memory_context, resolved.mcp_code_mode_active);
    defer allocator.free(base_prompt);
    if (resolved.mcp_client) |client| if (client.prompt) |section| {
        const next = try std.fmt.allocPrint(allocator, "{s}{s}", .{ base_prompt, section });
        allocator.free(base_prompt);
        base_prompt = next;
    };
    const system_prompt = if (resolved.active_tool_set != null)
        try tools_mod.tool_search.appendDeferredNames(allocator, base_prompt, resolved.tools)
    else
        base_prompt;
    defer if (resolved.active_tool_set != null) allocator.free(system_prompt);

    const model: ai.types.Model = .{
        .id = resolved.model_id,
        .provider = resolved.provider_name,
        .api = resolved.api_tag,
        .context_window = resolved.context_window,
        .max_output = resolved.max_output,
        .capabilities = resolved.capabilities,
    };

    var cancel = ai.stream.Cancel{};
    var ch = try agent.loop.AgentChannel.initWithDrop(
        allocator,
        16384,
        at.AgentEvent.deinit,
        allocator,
    );
    defer ch.deinit();

    // Validate that resolve() populated all required pointers before
    // wiring them into the agent loop. Catches wiring errors at startup
    // rather than as a use-after-free mid-loop.
    try resolved.validate();

    // v3.x — shared HTTP client for the parent agent loop AND subagents.
    // Creating one client here (instead of inside `agentLoop`) lets us
    // pass the same warm TLS connection pool to subagents, avoiding a
    // new TLS handshake from a deeply nested thread (which can stall
    // under gvisor's userspace netstack).
    var shared_http_client = ai.http.Client{ .allocator = allocator, .io = io };
    var shared_proxy_arena: ?std.heap.ArenaAllocator = null;
    defer {
        shared_http_client.deinit();
        if (shared_proxy_arena) |*a| a.deinit();
    }
    shared_proxy_arena = ai.http.setupClientFromEnv(&shared_http_client, allocator, environ_map) catch |e| blk: {
        ai.log.log(.warn, "print", "proxy_setup_failed", "err={s}", .{@errorName(e)});
        break :blk null;
    };
    // Wire the shared client into the subagent Ctx so spawned subagents
    // reuse it instead of creating their own.
    resolved.subagent_ctx.http_client = &shared_http_client;
    resolved.subagent_ctx.mcp_client = resolved.mcp_client;

    var persist_ctx: PersistCtx = .{
        .writer = persistence_mod.IncrementalSave.init(allocator, io),
        .info = .{
            .parent_dir = session_state.parent_dir,
            .session_id = session_state.session_id,
            .created_at_ms = session_state.created_at_ms,
            .provider_name = resolved.provider_name,
            .model_id = resolved.model_id,
            .api_tag = resolved.api_tag,
            .thinking_level = cfg.thinking.toString(),
            .active_branch = session_state.tree.active,
        },
        .cost_state = &session_state.cost_state,
    };
    defer persist_ctx.writer.deinit();

    var loop_cfg: agent.loop.Config = .{
        .model = model,
        .system_prompt = system_prompt,
        .tools = resolved.tools,
        .active_tool_set = resolved.active_tool_set,
        .registry = &resolved.registry,
        .cancel = &cancel,
        .guardrails = resolved.guardrail_state,
        .nudge_on_finish_task = true,
        .nudge_on_autocontinue = cfg.autocontinue,
        .max_full_tool_results = resolved.max_full_tool_results,
        .offload_dir = offload_dir_path,
        .cost_state = &session_state.cost_state,
        .on_turn_complete = PersistCtx.onTurnComplete,
        .on_turn_complete_userdata = &persist_ctx,
        .hook_userdata = @ptrCast(resolved.session_gates),
        .role_denied = permissions_mod.SessionGates.roleDenied,
        .before_tool_call = permissions_mod.SessionGates.beforeToolCall,
        .text_tool_call_fallback = cfg.text_tool_call_fallback,
        .reducer_dump_dir = events_dir_path,
        .compress_fn = if (resolved.compression.enabled) compression_mod.compressToolResultInjected else null,
        .compress_ctx = if (resolved.compression.enabled) @ptrCast(&session_state.compression_ctx) else null,
        .stream_options = .{
            .api_key = resolved.api_key,
            .auth_token = resolved.auth_token,
            .base_url = resolved.base_url,
            .environ_map = environ_map,
            .thinking = cfg.thinking,
            .timeouts = config_mod.resolveTimeouts(cfg, environ_map),
            .retry_policy = resolved.retry_policy,
            .http_trace_dir = config_mod.resolveHttpTraceDir(cfg, environ_map),
            .headers = resolved.attribution_headers,
            .session_id = session_state.id(),
        },
        .http_client = &shared_http_client,
    };
    // v3.x — bypass the vision capability gate when --force-image is set.
    loop_cfg.force_image = cfg.force_image;
    if (config_mod.resolveMaxTurns(cfg, environ_map)) |v| loop_cfg.max_turns = v;
    const worker_args: WorkerArgs = .{
        .allocator = allocator,
        .io = io,
        .transcript = &session_state.transcript,
        .config = loop_cfg,
        .ch = &ch,
    };
    const worker = try std.Thread.spawn(.{}, workerMain, .{worker_args});
    var worker_joined = false;
    defer if (!worker_joined) worker.join();

    // ── Optional orchestrator registration ──────────────────────────
    //
    // When `--register <url>` (or FRANKY_ORCHESTRATOR_URL) is set,
    // we register the agent with a remote orchestrator after the SSE
    // listener is up.
    const orchestrator_url: ?[]const u8 = blk: {
        if (cfg.register_url) |u| if (u.len > 0) break :blk u;
        if (environ_map.get("FRANKY_ORCHESTRATOR_URL")) |v| if (v.len > 0) break :blk v;
        break :blk null;
    };

    // ── Optional SSE listener ────────────────────────────────────
    //
    // Only bind an SSE HTTP server when an orchestrator URL is
    // configured via `--register <url>` or FRANKY_ORCHESTRATOR_URL.
    // Print mode is purely a stdout pipeline — no server needed.
    var sse_server: ?*sse_mod.SseBroadcaster = null;
    var sse_server_storage: sse_mod.SseBroadcaster = undefined;
    var sse_accept_thread: ?std.Thread = null;
    const sse_port: u16 = cfg.proxy_port orelse @as(u16, 8787);
    var orchestrator_owned: ?[]const u8 = null;

    if (orchestrator_url != null) {
        var addr = std.Io.net.IpAddress.parseIp4(default_sse_host, sse_port) catch {
            ai.log.log(.err, "sse", "listen", "failed to parse address", .{});
            return;
        };
        var listener = std.Io.net.IpAddress.listen(&addr, io, .{
            .kernel_backlog = 8,
            .reuse_address = true,
        }) catch {
            ai.log.log(.err, "sse", "listen", "failed to bind SSE listener on port {d}", .{sse_port});
            return;
        };
        defer {
            if (sse_accept_thread == null) listener.deinit(io);
        }
        sse_server_storage = sse_mod.SseBroadcaster.init(allocator, io);
        sse_server = &sse_server_storage;

        // Spawn the accept loop on a background thread.
        const ctx = allocator.create(SseAcceptCtx) catch {
            listener.deinit(io);
            return;
        };
        ctx.* = .{ .allocator = allocator, .listener = listener, .broadcaster = sse_server.?, .io = io };
        const accept_args = SseAcceptArgs{ .ctx = ctx };
        sse_accept_thread = std.Thread.spawn(.{}, sseAcceptLoop, .{accept_args}) catch blk: {
            allocator.destroy(ctx);
            listener.deinit(io);
            sse_server = null;
            break :blk null;
        };

        // Register with orchestrator (best-effort) when configured.
        if (orchestrator_url) |ourl| {
            orchestrator.register(
                allocator,
                io,
                ourl,
                session_state.id(),
                sse_port,
                resolved.model_id,
                resolved.active_role.toString(),
                environ_map,
            );
            // Borrow, don't dupe: `ourl` points into cfg/environ_map, which
            // outlives this function. A `try` here would early-return past
            // the accept-thread join + listener teardown in the defer below.
            orchestrator_owned = ourl;
        }
    }

    // Stderr notice.
    {
        var stderr_buf: [512]u8 = undefined;
        var stderr = std.Io.File.stderr().writer(io, &stderr_buf);
        if (sse_server != null) {
            if (orchestrator_url != null) {
                stderr.interface.print(
                    "franky · SSE listener on http://127.0.0.1:{d}/ · registered with orchestrator\n",
                    .{sse_port},
                ) catch {};
            } else {
                stderr.interface.print(
                    "franky · SSE listener on http://127.0.0.1:{d}/events\n",
                    .{sse_port},
                ) catch {};
            }
        }
        stderr.interface.flush() catch {};
    }

    defer {
        if (sse_accept_thread) |t| {
            // Signal the accept loop to stop by closing all subscribers.
            // The listener will cause accept() to error on next iteration.
            sse_server.?.events_mutex.lockUncancelable(io);
            for (sse_server.?.subs[0..]) |maybe| {
                if (maybe) |sub| sub.close();
            }
            sse_server.?.events_mutex.unlock(io);
            t.join();
        }
        if (sse_server) |srv| srv.deinit();
        if (orchestrator_owned) |ourl| {
            if (!cfg.no_session) {
                orchestrator.unregister(allocator, io, ourl, session_state.id(), environ_map);
            }
            // Borrowed from cfg/environ_map — not freed here.
        }
    }

    var saw_error = false;
    var error_message: ?[]const u8 = null;
    defer if (error_message) |message| allocator.free(message);
    var max_turns_exceeded = false;
    var num_turns: u32 = 0;
    while (ch.next(io)) |ev| {
        switch (ev) {
            .message_update => |u| switch (u) {
                .text => |t| if (cfg.output_format == .text) {
                    stdout.interface.writeAll(t.delta) catch {};
                },
                else => {},
            },
            .tool_execution_start => |s| {
                ai.log.log(.info, "tool", "start", "id={s} name={s}", .{ s.call_id, s.name });
            },
            .tool_execution_end => |e| {
                ai.log.log(.info, "tool", "end", "id={s} is_error={}", .{ e.call_id, e.result.is_error });
            },
            .turn_start => num_turns += 1,
            .agent_error => |details| {
                ai.log.log(.err, "agent", "error", "code={s} message={s}", .{ details.code.toString(), details.message });
                if (details.is_fatal) {
                    saw_error = true;
                    max_turns_exceeded = details.code == .max_turns_exceeded;
                    if (cfg.output_format == .text) {
                        stdout.interface.print("\nError ({s}): {s}\n", .{ details.code.toString(), details.message }) catch {};
                        stdout.interface.flush() catch {};
                    } else {
                        if (error_message) |message| allocator.free(message);
                        error_message = allocator.dupe(u8, details.message) catch null;
                    }
                }
            },
            .turn_end => if (cfg.output_format == .text) {
                stdout.interface.writeAll("\n") catch {};
                stdout.interface.flush() catch {};
            },
            else => {},
        }
        // Broadcast to SSE subscribers when active.
        if (sse_server) |srv| {
            if (sse_mod.renderFrame(allocator, ev)) |frame| {
                srv.broadcastEvent(frame);
                allocator.free(frame);
            } else |_| {}
        }
        ev.deinit(allocator);
    }

    stdout.interface.flush() catch {};

    // Join before reading the final transcript or reusing the worker's writer.
    worker.join();
    worker_joined = true;

    // Capture any partial turn left behind on error, then save branch metadata
    // without rewriting the active transcript.
    persist_ctx.persist(&session_state.transcript, .checkpoint);
    if (session_state.parent_dir != null) {
        session_state.persistBranches(allocator, io);
    }

    if (cfg.output_format == .json) {
        try writePrintResult(
            allocator,
            &stdout.interface,
            &session_state.transcript,
            &session_state.cost_state,
            if (cfg.no_session) "" else session_state.id(),
            resolved.model_id,
            if (max_turns_exceeded) "error_max_turns" else if (saw_error) "error_during_execution" else "success",
            error_message,
            num_turns,
            elapsedMillis(agent_started_ms),
        );
    }

    if (saw_error) {
        // process.exit bypasses defers.
        persist_ctx.writer.deinit();
        if (error_message) |message| allocator.free(message);
        std.process.exit(1);
    }
}

fn elapsedMillis(started_ms: i64) u64 {
    return @intCast(@max(0, ai.stream.nowMillis() - started_ms));
}

/// Serialize the final result after session persistence. All dynamic text is
/// escaped by std.json, including model output containing arbitrary Unicode.
fn writePrintResult(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    transcript: *const agent.loop.Transcript,
    cost_state: *const ai.types.CostState,
    session_id: []const u8,
    model_id: []const u8,
    subtype: []const u8,
    error_message: ?[]const u8,
    num_turns: u32,
    duration_ms: u64,
) !void {
    var usage = try persistence_mod.aggregateTranscriptUsage(allocator, transcript);
    defer usage.deinit(allocator);
    const result = try lastAssistantText(allocator, transcript);
    defer allocator.free(result);
    const envelope: persistence_mod.PrintResultEnvelope = .{
        .subtype = subtype,
        .is_error = !std.mem.eql(u8, subtype, "success"),
        .result = result,
        .error_message = error_message,
        .session_id = session_id,
        .num_turns = num_turns,
        .duration_ms = duration_ms,
        .duration_api_ms = cost_state.total_api_duration_ms,
        .total_cost_usd = usage.total_cost_usd,
        .has_unknown_cost = usage.has_unknown_cost,
        .usage = usage.totals,
        .model = model_id,
    };
    const json = try std.json.Stringify.valueAlloc(allocator, envelope, .{
        .emit_null_optional_fields = false,
    });
    defer allocator.free(json);
    try writer.writeAll(json);
    try writer.writeByte('\n');
    try writer.flush();
}

fn lastAssistantText(allocator: std.mem.Allocator, transcript: *const agent.loop.Transcript) ![]u8 {
    var i = transcript.messages.items.len;
    while (i > 0) {
        i -= 1;
        const message = transcript.messages.items[i];
        if (message.role != .assistant) continue;
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(allocator);
        for (message.content) |block| switch (block) {
            .text => |t| try text.appendSlice(allocator, t.text),
            else => {},
        };
        return text.toOwnedSlice(allocator);
    }
    return allocator.dupe(u8, "");
}

// ─── agent-loop worker thread ─────────────────────────────────────

const PersistCtx = struct {
    writer: persistence_mod.IncrementalSave,
    info: session_create.PersistInfo,
    cost_state: *const ai.types.CostState,

    fn onTurnComplete(userdata: ?*anyopaque, transcript: *const agent.loop.Transcript) void {
        const self: *PersistCtx = @ptrCast(@alignCast(userdata orelse return));
        self.persist(transcript, .turn_complete);
    }

    fn persist(self: *PersistCtx, transcript: *const agent.loop.Transcript, reason: persistence_mod.IncrementalSave.SaveReason) void {
        session_create.persistLive(&self.writer, self.info, transcript, self.cost_state, reason) catch |err| {
            ai.log.log(.err, "session", "persist_failed", "error={s}", .{@errorName(err)});
        };
    }
};

const WorkerArgs = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    transcript: *agent.loop.Transcript,
    config: agent.loop.Config,
    ch: *agent.loop.AgentChannel,
};

const SseAcceptArgs = struct {
    ctx: *SseAcceptCtx,
};

const SseAcceptCtx = struct {
    allocator: std.mem.Allocator,
    listener: std.Io.net.Server,
    broadcaster: *sse_mod.SseBroadcaster,
    io: std.Io,
};

fn sseAcceptLoop(args: SseAcceptArgs) void {
    const ctx = args.ctx;
    defer {
        ctx.listener.deinit(ctx.io);
        ctx.allocator.destroy(ctx);
    }
    while (true) {
        var stream = ctx.listener.accept(ctx.io) catch |err| switch (err) {
            error.Canceled => continue,
            else => return,
        };
        const hargs = HandleConnArgs{ .broadcaster = ctx.broadcaster, .stream = stream, .io = ctx.io };
        const t = std.Thread.spawn(.{}, handleSseConn, .{hargs}) catch {
            stream.close(ctx.io);
            continue;
        };
        t.detach();
    }
}

const HandleConnArgs = struct {
    broadcaster: *sse_mod.SseBroadcaster,
    stream: std.Io.net.Stream,
    io: std.Io,
};

fn handleSseConn(args: HandleConnArgs) void {
    var stream = args.stream;
    defer stream.close(args.io);

    var hdr_buf: [4096]u8 = undefined;
    const hdr_len = sse_mod.readHeaders(&stream, args.io, &hdr_buf) catch {
        sse_mod.respondStatus(&stream, args.io, 400, "Bad Request");
        return;
    };
    const headers = hdr_buf[0..hdr_len.consumed];
    const req = sse_mod.parseRequest(headers) orelse {
        sse_mod.respondStatus(&stream, args.io, 400, "Bad Request");
        return;
    };

    if (std.mem.eql(u8, req.method, "GET") and std.mem.eql(u8, req.path, "/health")) {
        sse_mod.respondJson(&stream, args.io, 200, "{\"ok\":true}");
        return;
    }
    if (std.mem.eql(u8, req.method, "GET") and std.mem.eql(u8, req.path, "/events")) {
        sse_mod.handleSseRequest(args.broadcaster, &stream, args.io, req.last_event_id orelse 0);
        return;
    }
    sse_mod.respondStatus(&stream, args.io, 404, "Not Found");
}

fn workerMain(args: WorkerArgs) void {
    agent.loop.agentLoop(args.allocator, args.io, args.transcript, args.config, args.ch);
}

// ─── model alias resolution ──────────────────────────────────────

/// Short aliases for the common Anthropic models. Anything that isn't
/// a known short alias is returned unchanged, so users can still pass
/// full API ids like `claude-opus-4-6` or dated snapshots like
/// `claude-haiku-4-5-20251001`.
///
/// Alias choices prioritize "what a user probably means" over strict
/// naming — `opus`/`sonnet`/`haiku` resolve to the current
/// extended-thinking-capable model in each tier (Opus 4.6, Sonnet 4.6,
/// Haiku 4.5). For the newer adaptive-only Opus 4.7, use the explicit
/// alias or id.
pub fn resolveAnthropicAlias(input: []const u8) []const u8 {
    const aliases = [_]struct { []const u8, []const u8 }{
        .{ "opus", "claude-opus-4-6" },
        .{ "opus-4-6", "claude-opus-4-6" },
        .{ "opus-4.6", "claude-opus-4-6" },
        .{ "opus-4-7", "claude-opus-4-7" },
        .{ "opus-4.7", "claude-opus-4-7" },
        .{ "sonnet", "claude-sonnet-4-6" },
        .{ "sonnet-4-6", "claude-sonnet-4-6" },
        .{ "sonnet-4.6", "claude-sonnet-4-6" },
        .{ "haiku", "claude-haiku-4-5" },
        .{ "haiku-4-5", "claude-haiku-4-5" },
        .{ "haiku-4.5", "claude-haiku-4-5" },
    };
    for (aliases) |kv| {
        if (std.mem.eql(u8, input, kv[0])) return kv[1];
    }
    return input;
}

// ─── log level resolution ────────────────────────────────────────

/// v1.19.0 — extract the bare global level from a spec that may
/// contain comma-separated `scope:level` entries. Returns null when
/// the input is only scope overrides with no global level.
fn extractGlobalLevel(s: []const u8) ?ai.log.Level {
    var it = std.mem.splitScalar(u8, s, ',');
    var result: ?ai.log.Level = null;
    while (it.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        // Skip scope:level entries — they don't set the global level.
        if (std.mem.indexOfScalar(u8, trimmed, ':')) |_| continue;
        if (ai.log.Level.fromString(trimmed)) |l| result = l;
    }
    return result;
}

/// v1.19.0 — register per-scope level overrides from a spec string
/// in the form `scope:level,scope:level,...`. Non-override entries
/// (bare level names) are silently ignored.
pub fn applyScopeOverrides(s: []const u8) void {
    var it = std.mem.splitScalar(u8, s, ',');
    while (it.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        const colon = std.mem.indexOfScalar(u8, trimmed, ':') orelse continue;
        const scope = std.mem.trim(u8, trimmed[0..colon], " \t");
        const level_str = std.mem.trim(u8, trimmed[colon + 1 ..], " \t");
        if (scope.len > 0) {
            if (ai.log.Level.fromString(level_str)) |l| {
                ai.log.setScopeLevel(scope, l);
            }
        }
    }
}

pub fn resolveLogLevel(cfg: *const cli_mod.Config, environ: std.process.Environ) ai.log.Level {
    // 1. Explicit CLI flag wins (extract global level from compound spec).
    if (cfg.log_level) |s| {
        if (extractGlobalLevel(s)) |l| return l;
        if (ai.log.Level.fromString(s)) |l| return l; // backward compat
    }
    // 2. FRANKY_LOG env var.
    if (environ.getPosix("FRANKY_LOG")) |s| {
        if (extractGlobalLevel(s)) |l| return l;
        if (ai.log.Level.fromString(s)) |l| return l;
    }
    // 3. FRANKY_DEBUG=1 → debug.
    if (environ.getPosix("FRANKY_DEBUG")) |v| {
        if (v.len > 0 and v[0] != '0') return .debug;
    }
    // 4. --verbose → info.
    if (cfg.verbose) return .info;
    // 5. Default: warnings and errors only.
    return .warn;
}

/// Resolve log level from environ_map only (no cfg available).
/// Used by `runUpdate` which dispatches before CLI parse.
/// Precedence: FRANKY_LOG → FRANKY_DEBUG → warn (default).
pub fn resolveLogLevelMap(environ_map: *const std.process.Environ.Map) ai.log.Level {
    if (environ_map.get("FRANKY_LOG")) |s| {
        if (extractGlobalLevel(s)) |l| return l;
        if (ai.log.Level.fromString(s)) |l| return l;
    }
    if (environ_map.get("FRANKY_DEBUG")) |v| {
        if (v.len > 0 and v[0] != '0') return .debug;
    }
    return .warn;
}

/// Resolve `ai.registry.Timeouts` for this run.
///
/// Precedence per field: CLI flag → env var → autodetected default.
///
/// The autodetected default is normally `Timeouts{}` (the §G.4
/// standard), but bumps `first_byte_ms` to 10 minutes when
/// `cfg.base_url` points at a loopback host (Ollama on
/// `localhost:11434`, LM-Studio on `localhost:1234`, vLLM on
/// `localhost:8000`, …). Local LLMs commonly take longer than
/// 30 s to emit a first token under reasoning workloads, and the
/// hard cap surfaced as the misleading `transport: http error:
/// Timeout` the user reported pre-v1.10. An explicit
/// `--first-byte-timeout-ms` (or env var) still wins.
///
/// Map-based so every mode (print stays on the live `Environ`;
/// interactive/rpc/proxy hold a `Map`) can share the same resolver.
pub fn resolveTimeoutsFromMap(
    cfg: *const cli_mod.Config,
    environ_map: *const std.process.Environ.Map,
) ai.registry.Timeouts {
    var t: ai.registry.Timeouts = .{};
    if (isLoopbackBaseUrl(cfg.base_url)) t.first_byte_ms = 600_000;

    if (cfg.connect_timeout_ms) |v| t.connect_ms = v else if (parseEnvMapU32(environ_map, "FRANKY_CONNECT_TIMEOUT_MS")) |v| t.connect_ms = v;
    if (cfg.upload_timeout_ms) |v| t.upload_ms = v else if (parseEnvMapU32(environ_map, "FRANKY_UPLOAD_TIMEOUT_MS")) |v| t.upload_ms = v;
    if (cfg.first_byte_timeout_ms) |v| t.first_byte_ms = v else if (parseEnvMapU32(environ_map, "FRANKY_FIRST_BYTE_TIMEOUT_MS")) |v| t.first_byte_ms = v;
    if (cfg.event_gap_timeout_ms) |v| t.event_gap_ms = v else if (parseEnvMapU32(environ_map, "FRANKY_EVENT_GAP_TIMEOUT_MS")) |v| t.event_gap_ms = v;
    return t;
}

fn parseEnvMapU32(map: *const std.process.Environ.Map, key: []const u8) ?u32 {
    const v = map.get(key) orelse return null;
    return std.fmt.parseInt(u32, v, 10) catch null;
}

/// Resolve the agent loop's `max_turns` cap from the CLI flag, env
/// var, or null (caller falls back to `loop.Config.max_turns`'s
/// default). Precedence: `--max-turns` > `FRANKY_MAX_TURNS` > unset.
/// Settings/profile overlay layers in on top of this; see iter 4.
pub fn resolveMaxTurnsFromMap(
    cfg: *const cli_mod.Config,
    environ_map: *const std.process.Environ.Map,
) ?u32 {
    if (cfg.max_turns) |v| return v;
    if (parseEnvMapU32(environ_map, "FRANKY_MAX_TURNS")) |v| return v;
    return null;
}

/// v2.13 — resolve retry policy from CLI flags, settings, or defaults.
/// Callers pass their `cfg` and settings to build a `retry_mod.Policy`
/// that providers can use instead of the hard-coded defaults.
pub fn resolveRetryPolicyFromMap(
    cfg: *const cli_mod.Config,
    settings: ?*const settings_mod.Settings,
) ai.retry.Policy {
    var p: ai.retry.Policy = .{};
    if (cfg.retry_max_attempts) |v| {
        p.max_retries = v;
    } else if (settings) |s| {
        if (s.retry_max_attempts) |v| p.max_retries = v;
    }
    if (cfg.retry_max_total_ms) |v| {
        p.max_total_delay_ms = v;
    } else if (settings) |s| {
        if (s.retry_max_total_ms) |v| p.max_total_delay_ms = v;
    }
    if (cfg.retry_base_delay_ms) |v| {
        p.base_delay_ms = v;
    }
    return p;
}

/// v1.13.0 — resolve the log-file destination for this run.
/// Precedence: `--log-file` flag → `FRANKY_LOG_FILE` env var → null.
/// Returned slice is borrowed from `cfg` (CLI arena) or
/// `environ_map` (process env); both outlive the logger.
pub fn resolveLogFileFromMap(
    cfg: *const cli_mod.Config,
    environ_map: *const std.process.Environ.Map,
) ?[]const u8 {
    if (cfg.log_file) |p| if (p.len > 0) return p;
    if (environ_map.get("FRANKY_LOG_FILE")) |p| if (p.len > 0) return p;
    return null;
}

/// v1.16.1 — resolve `--http-trace-dir`.
/// Precedence: CLI flag → `FRANKY_HTTP_TRACE_DIR` env var → null.
pub fn resolveHttpTraceDirFromMap(
    cfg: *const cli_mod.Config,
    environ_map: *const std.process.Environ.Map,
) ?[]const u8 {
    if (cfg.http_trace_dir) |p| if (p.len > 0) return p;
    if (environ_map.get("FRANKY_HTTP_TRACE_DIR")) |p| if (p.len > 0) return p;
    return null;
}

/// v1.18.0 — true when the user wants per-session log files.
/// Precedence: `--log-per-session` CLI flag → non-empty
/// `FRANKY_LOG_PER_SESSION` env var → false.
pub fn resolveLogPerSessionFromMap(
    cfg: *const cli_mod.Config,
    environ_map: *const std.process.Environ.Map,
) bool {
    if (cfg.log_per_session) return true;
    if (environ_map.get("FRANKY_LOG_PER_SESSION")) |v| if (v.len > 0) return true;
    return false;
}

/// v1.18.0 — build the per-session log path from the active
/// session id. Prefers `$FRANKY_HOME/logs/<id>.log`; falls back
/// to `$HOME/.franky/logs/<id>.log`. Returns null when neither
/// env var is set. Caller owns the slice and frees it.
pub fn buildPerSessionLogPath(
    allocator: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    session_id: []const u8,
) !?[]u8 {
    const filename = try std.fmt.allocPrint(allocator, "{s}.log", .{session_id});
    defer allocator.free(filename);
    if (environ_map.get("FRANKY_HOME")) |h| if (h.len > 0) {
        return try std.fs.path.join(allocator, &.{ h, "logs", filename });
    };
    if (environ_map.get("HOME")) |h| if (h.len > 0) {
        return try std.fs.path.join(allocator, &.{ h, ".franky", "logs", filename });
    };
    return null;
}

/// v1.18.0 — re-init the leveled logger to the per-session
/// path when `--log-per-session` is on AND the user didn't pass
/// an explicit `--log-file`. No-op otherwise. Best-effort: a
/// reopen failure leaves the previous sink active so logging
/// continues to wherever it was already going.
pub fn maybeReinitLoggerForSession(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: *const cli_mod.Config,
    environ_map: *const std.process.Environ.Map,
    session_id: []const u8,
) void {
    // Explicit `--log-file` always wins; never override it.
    if (resolveLogFileFromMap(cfg, environ_map)) |_| return;
    if (!resolveLogPerSessionFromMap(cfg, environ_map)) return;
    const path = (buildPerSessionLogPath(allocator, environ_map, session_id) catch return) orelse return;
    defer allocator.free(path);
    const level: ai.log.Level = ai.log.currentLevel();
    ai.log.initWithFile(io, level, path) catch {
        // Keep the previous sink (stderr or the auto-divert path).
    };
}

/// v1.19.0 — load layered settings.json (project → user) using
/// the same path resolution as `resolveProviderIo`. Returns the
/// fresh `Settings` so callers can apply overlays. Caller owns
/// the returned struct and must `deinit` it.
///
/// Failure modes: a malformed JSON layer surfaces as
/// `SettingsError.MalformedJson` from `loadLayered`; this helper
/// catches that and returns built-in defaults so a bad file
/// can't abort startup. (The malformed-file case is already
/// surfaced in logs by callers that want to know.)
pub fn loadSettingsForOverlay(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
) !settings_mod.Settings {
    const home = environ.getPosix("FRANKY_HOME") orelse environ.getPosix("HOME");
    const pwd = environ.getPosix("PWD");
    return settings_mod.loadLayered(allocator, io, pwd, home) catch
        try settings_mod.defaults(allocator);
}

/// v3.x — resolve the per-image byte cap. Precedence:
/// settings `max_image_bytes` > built-in default.
pub fn resolveMaxImageBytes(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
) usize {
    const home = environ.getPosix("FRANKY_HOME") orelse environ.getPosix("HOME");
    const pwd = environ.getPosix("PWD");
    return resolveMaxImageBytesDirs(allocator, io, pwd, home);
}

/// v3.x — same as `resolveMaxImageBytes` but takes the environ *map*
/// (the form stored on `Session`). Used by RPC/proxy mode drivers that
/// only retain `environ_map`, not the `Environ` handle.
pub fn resolveMaxImageBytesFromMap(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
) usize {
    const home = environ_map.get("FRANKY_HOME") orelse environ_map.get("HOME");
    const pwd = environ_map.get("PWD");
    return resolveMaxImageBytesDirs(allocator, io, pwd, home);
}

/// Shared implementation — loads settings from the given dirs and
/// returns `max_image_bytes` or the built-in default.
fn resolveMaxImageBytesDirs(
    allocator: std.mem.Allocator,
    io: std.Io,
    pwd: ?[]const u8,
    home: ?[]const u8,
) usize {
    var settings = settings_mod.loadLayered(allocator, io, pwd, home) catch
        return settings_mod.default_max_image_bytes;
    defer settings.deinit();
    return settings.max_image_bytes orelse settings_mod.default_max_image_bytes;
}

/// v3.x — load every `--image <path>` file plus the optional stdin
/// image, base64-encode them, and append `.image` content blocks to
/// `out`. Each block owns its `data` + `mime_type` from `allocator`;
/// ownership transfers to the caller (typically into a transcript
/// message, freed via `Message.deinit`).
///
/// Errors surface as Zig errors; the mode driver maps them to a
/// stderr message + non-zero exit.
fn loadImageBlocks(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: *const cli_mod.Config,
    max_bytes: usize,
    out: *std.ArrayList(ai.types.ContentBlock),
) !void {
    const utils = ai.utils;
    // File paths — delegate to the shared helper so the
    // open/stat/read/validate/encode sequence lives in one place.
    for (cfg.images) |path| {
        const cb = utils.loadImageBlockFromPath(allocator, io, path, max_bytes) catch |err| {
            ai.log.log(.warn, "image", "load", "{s}: {s}", .{ path, @errorName(err) });
            return err;
        };
        try out.append(allocator, cb);
    }
    // stdin image.
    if (cfg.image_stdin) {
        const stdin = std.Io.File.stdin();
        var raw: std.ArrayList(u8) = .empty;
        defer raw.deinit(allocator);
        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = std.posix.read(stdin.handle, &chunk) catch |err| {
                ai.log.log(.warn, "image", "stdin", "read: {s}", .{@errorName(err)});
                return err;
            };
            if (n == 0) break;
            // Check before appending for strict max_bytes enforcement.
            if (max_bytes != 0 and raw.items.len + n > max_bytes) return error.PayloadTooLarge;
            try raw.appendSlice(allocator, chunk[0..n]);
        }
        const cb = try utils.imageBlockFromBytes(allocator, raw.items, cfg.image_stdin_mime, max_bytes);
        try out.append(allocator, cb);
    }
}

/// v1.19.0 — copy the relevant settings.json overlay fields onto
/// `bash_state`. Today this is just `tools.bash.timeoutMs`; the
/// per-call `timeoutMs` arg always wins. Idempotent; safe to call
/// after `SessionBashState.init`.
pub fn applyBashSettingsOverlay(
    bash_state: *tools_mod.bash.SessionBashState,
    settings: *const settings_mod.Settings,
) void {
    if (settings.bash_timeout_ms) |ms| {
        bash_state.default_timeout_ms_override = ms;
    }
}

/// v1.19.0 — copy the relevant settings.json overlay fields onto
/// `read_ctx`. Today this is just `tools.read.maxBytes`; the
/// per-call `limit` arg always wins. Idempotent.
pub fn applyReadSettingsOverlay(
    read_ctx: *tools_mod.read.ReadCtx,
    settings: *const settings_mod.Settings,
) void {
    if (settings.read_max_bytes) |b| {
        read_ctx.max_bytes_without_limit_override = b;
    }
}

/// v1.19.0 — pre-seed a `permissions.Store` from settings.json's
/// `permissions.{always_allow,always_deny}.{tools,bash}` arrays
/// and the `permissions.{ask_all,yes_to_all}` scalars. Call after
/// `Store.init` and before applying CLI flags so CLI always wins
/// (CLI just adds entries; deny still beats allow in `Store.check`
/// regardless of which layer added them).
pub fn applyPermissionsSettingsOverlay(
    store: *permissions_mod.Store,
    settings: *const settings_mod.Settings,
) !void {
    if (settings.permissions_ask_all) |b| store.ask_all = b;
    if (settings.permissions_yes_to_all) |b| store.yes_to_all = b;
    for (settings.permissions_always_allow_tools) |t| {
        try store.addBareEntry(t, .allow, false);
    }
    for (settings.permissions_always_deny_tools) |t| {
        try store.addBareEntry(t, .deny, false);
    }
    for (settings.permissions_always_allow_bash) |fp| {
        try store.addBareEntry(fp, .allow, true);
    }
    for (settings.permissions_always_deny_bash) |fp| {
        try store.addBareEntry(fp, .deny, true);
    }
}

/// v1.19.0 — settings-layer default for `--prompts`. CLI flag
/// always wins. Returns `true` when prompts should be enabled
/// at this layer (settings says so AND CLI didn't set it).
pub fn resolvePromptsDefault(
    cfg: *const cli_mod.Config,
    settings: *const settings_mod.Settings,
) bool {
    if (cfg.prompts) return true; // CLI wins.
    return settings.prompts_default orelse false;
}

/// Backfill `cfg.max_turns` from `settings.max_turns` when the CLI
/// (or profile, via `applyToCfg` which already ran) didn't set it.
/// Preserves the precedence chain CLI > profile > settings > env >
/// default — `resolveMaxTurnsFromMap` then sees a populated `cfg`
/// before it falls through to the env-var lookup.
pub fn applyMaxTurnsSettingsOverlay(
    cfg: *cli_mod.Config,
    settings: *const settings_mod.Settings,
) void {
    if (cfg.max_turns != null) return; // CLI / profile already set it.
    if (settings.max_turns) |v| cfg.max_turns = v;
}

/// v2.13 — apply `settings.retry_max_attempts` and
/// `settings.retry_max_total_ms` to `cfg` when the CLI didn't
/// set them (or a profile didn't). Follows the same pattern as
/// `applyMaxTurnsSettingsOverlay`.
pub fn applyRetrySettingsOverlay(
    cfg: *cli_mod.Config,
    settings: *const settings_mod.Settings,
) void {
    if (cfg.retry_max_attempts == null) {
        cfg.retry_max_attempts = settings.retry_max_attempts;
    }
    if (cfg.retry_max_total_ms == null) {
        cfg.retry_max_total_ms = settings.retry_max_total_ms;
    }
}

/// True when `base_url` parses to a loopback host. Whole-host
/// match (not substring) so we don't false-positive on
/// `https://localhost-prod.example.com/`.
pub fn isLoopbackBaseUrl(maybe_url: ?[]const u8) bool {
    const url = maybe_url orelse return false;
    const after_scheme = blk: {
        if (std.mem.indexOf(u8, url, "://")) |i| break :blk url[i + 3 ..];
        break :blk url;
    };
    // Bracketed IPv6 host: `[::1]` (port follows after `]`).
    if (after_scheme.len > 0 and after_scheme[0] == '[') {
        const close = std.mem.indexOfScalar(u8, after_scheme, ']') orelse return false;
        const inner = after_scheme[1..close];
        return std.mem.eql(u8, inner, "::1");
    }
    const host_end = std.mem.indexOfAny(u8, after_scheme, ":/?#") orelse after_scheme.len;
    const host = after_scheme[0..host_end];
    return std.mem.eql(u8, host, "localhost") or
        std.mem.eql(u8, host, "127.0.0.1") or
        std.mem.eql(u8, host, "::1");
}

// ─── provider selection ──────────────────────────────────────────

/// Re-exported from session.create — canonical definition for
/// persistence-header metadata across all modes.
pub const ProviderInfo = session_create.ProviderInfo;

pub fn resolveProvider(
    allocator: std.mem.Allocator,
    environ: std.process.Environ,
    cfg: *cli_mod.Config,
) !ProviderInfo {
    return resolveProviderIo(allocator, null, environ, cfg);
}

/// Variant that consults `$FRANKY_HOME/auth.json` via `io`. The
/// `resolveProvider` wrapper above preserves the older call-free
/// signature that tests use; callers from the CLI dispatcher pass
/// their real `io` so the auth-file layer actually runs.
pub fn resolveProviderIo(
    allocator: std.mem.Allocator,
    io: ?std.Io,
    environ: std.process.Environ,
    cfg: *cli_mod.Config,
) !ProviderInfo {
    const a = cfg.arena.allocator();

    var settings = try resolvePrintSettings(allocator, io, environ);
    defer settings.deinit();
    applyPrintThinkingOverride(cfg, &settings);

    var auth_state = try loadPrintAuthState(a, allocator, io, environ);
    defer if (auth_state) |*as| as.deinit();

    const models_extras = try loadPrintModelsExtras(a, allocator, io, environ);

    const creds = try resolvePrintCredentials(a, cfg, environ, auth_state);
    const chosen = choosePrintProvider(cfg, &creds, &settings);

    if (std.mem.eql(u8, chosen, "faux")) return buildPrintFauxConfig(a, cfg, models_extras);
    if (std.mem.eql(u8, chosen, "anthropic")) return buildPrintAnthropicConfig(a, cfg, &creds, &settings, models_extras);
    if (std.mem.eql(u8, chosen, "openai")) return buildPrintOpenaiConfig(a, cfg, &creds, &settings, models_extras);
    if (std.mem.eql(u8, chosen, "gateway")) return buildPrintGatewayConfig(a, cfg, environ, &creds, auth_state, models_extras);
    if (std.mem.eql(u8, chosen, "google-gemini") or std.mem.eql(u8, chosen, "gemini") or std.mem.eql(u8, chosen, "google")) return buildPrintGeminiConfig(a, cfg, &creds, models_extras);

    return error.UnknownProvider;
}

const PrintCredentials = struct {
    api_key: ?[]const u8 = null,
    auth_token: ?[]const u8 = null,
    openai_api_key: ?[]const u8 = null,
    gemini_api_key: ?[]const u8 = null,
    gemini_auth_token: ?[]const u8 = null,
    has_anthropic: bool = false,
    has_openai: bool = false,
    has_gemini: bool = false,
};

fn resolvePrintSettings(allocator: std.mem.Allocator, io: ?std.Io, environ: std.process.Environ) !settings_mod.Settings {
    if (io) |ioref| {
        const home = environ.getPosix("FRANKY_HOME") orelse environ.getPosix("HOME");
        const pwd = environ.getPosix("PWD");
        return settings_mod.loadLayered(allocator, ioref, pwd, home) catch try settings_mod.defaults(allocator);
    }
    return try settings_mod.defaults(allocator);
}

fn applyPrintThinkingOverride(cfg: *cli_mod.Config, settings: *const settings_mod.Settings) void {
    if (!cfg.thinking_explicit) {
        if (ai.types.ThinkingLevel.fromString(settings.thinking)) |lvl| {
            cfg.thinking = lvl;
        }
    }
}

fn loadPrintAuthState(a: std.mem.Allocator, allocator: std.mem.Allocator, io: ?std.Io, environ: std.process.Environ) !?auth_mod.Auth {
    if (io) |ioref| {
        const auth_path = try authJsonPath(a, environ);
        if (auth_path) |p| {
            return auth_mod.load(allocator, ioref, p) catch null;
        }
    }
    return null;
}

fn loadPrintModelsExtras(a: std.mem.Allocator, allocator: std.mem.Allocator, io: ?std.Io, environ: std.process.Environ) ![]const models_mod.Entry {
    if (io) |ioref| {
        const franky_home: ?[]const u8 = environ.getPosix("FRANKY_HOME");
        const home: ?[]const u8 = environ.getPosix("HOME");
        const models_path = try modelsJsonPathFrom(a, franky_home, home);
        if (models_path) |p| {
            const bytes = readWholeFileOpt(allocator, ioref, p) orelse return &.{};
            defer allocator.free(bytes);
            return models_mod.parseFromSlice(a, bytes) catch &.{};
        }
    }
    return &.{};
}

fn resolvePrintCredentials(a: std.mem.Allocator, cfg: *const cli_mod.Config, environ: std.process.Environ, auth_state: ?auth_mod.Auth) !PrintCredentials {
    const anthropic_file = if (auth_state) |as| as.get("anthropic") else null;
    const openai_file = if (auth_state) |as| as.get("openai") else null;
    const gemini_file = if (auth_state) |as| as.get("google-gemini") else null;

    const api_key: ?[]const u8 = blk: {
        if (cfg.api_key) |k| break :blk k;
        if (environ.getPosix("ANTHROPIC_API_KEY")) |k| break :blk try a.dupe(u8, k);
        if (anthropic_file) |rec| if (rec.api_key) |k| break :blk try a.dupe(u8, k);
        break :blk null;
    };
    const auth_token: ?[]const u8 = blk: {
        if (cfg.auth_token) |t| break :blk t;
        if (environ.getPosix("ANTHROPIC_AUTH_TOKEN")) |t| break :blk try a.dupe(u8, t);
        if (environ.getPosix("CLAUDE_CODE_OAUTH_TOKEN")) |t| break :blk try a.dupe(u8, t);
        if (anthropic_file) |rec| if (rec.access_token) |t| break :blk try a.dupe(u8, t);
        break :blk null;
    };
    const openai_api_key: ?[]const u8 = blk: {
        if (environ.getPosix("OPENAI_API_KEY")) |k| break :blk try a.dupe(u8, k);
        if (openai_file) |rec| if (rec.api_key) |k| break :blk try a.dupe(u8, k);
        break :blk null;
    };
    const gemini_api_key: ?[]const u8 = blk: {
        if (environ.getPosix("GEMINI_API_KEY")) |k| break :blk try a.dupe(u8, k);
        if (environ.getPosix("GOOGLE_API_KEY")) |k| break :blk try a.dupe(u8, k);
        if (gemini_file) |rec| if (rec.api_key) |k| break :blk try a.dupe(u8, k);
        break :blk null;
    };
    const gemini_auth_token: ?[]const u8 = blk: {
        if (gemini_file) |rec| if (rec.access_token) |t| break :blk try a.dupe(u8, t);
        break :blk null;
    };

    const has_anthropic = api_key != null or auth_token != null;
    const has_openai = openai_api_key != null or (cfg.api_key != null and !has_anthropic);
    const has_gemini = gemini_api_key != null or gemini_auth_token != null;

    return .{
        .api_key = api_key,
        .auth_token = auth_token,
        .openai_api_key = openai_api_key,
        .gemini_api_key = gemini_api_key,
        .gemini_auth_token = gemini_auth_token,
        .has_anthropic = has_anthropic,
        .has_openai = has_openai,
        .has_gemini = has_gemini,
    };
}

fn choosePrintProvider(cfg: *const cli_mod.Config, creds: *const PrintCredentials, settings: *const settings_mod.Settings) []const u8 {
    if (cfg.offline) return "faux";
    if (cfg.provider) |p| return p;
    if (creds.has_anthropic) return "anthropic";
    if (creds.has_openai) return "openai";
    if (creds.has_gemini) return "google-gemini";
    if (std.mem.eql(u8, settings.default_provider, "faux")) return "faux";
    return "faux";
}

fn buildPrintFauxConfig(a: std.mem.Allocator, cfg: *const cli_mod.Config, models_extras: []const models_mod.Entry) !ProviderInfo {
    const model = cfg.model orelse try a.dupe(u8, "faux-1");
    return finalize(a, .{
        .provider_name = "faux",
        .api_tag = "faux",
        .model_id = model,
        .api_key = null,
        .auth_token = null,
        .base_url = null,
        .context_window = 1_000_000,
        .max_output = 8192,
        .capabilities = undefined,
    }, cfg, models_extras);
}

fn buildPrintAnthropicConfig(a: std.mem.Allocator, cfg: *const cli_mod.Config, creds: *const PrintCredentials, settings: *const settings_mod.Settings, models_extras: []const models_mod.Entry) !ProviderInfo {
    if (creds.api_key == null and creds.auth_token == null) return error.MissingApiKey;
    const model = cfg.model orelse try a.dupe(u8, resolveAnthropicAlias(settings.default_model_anthropic));
    const resolved_model = resolveAnthropicAlias(model);
    return finalize(a, .{
        .provider_name = "anthropic",
        .api_tag = "anthropic-messages",
        .model_id = resolved_model,
        .api_key = creds.api_key,
        .auth_token = creds.auth_token,
        .base_url = null,
        .context_window = 1_000_000,
        .max_output = 8192,
        .capabilities = undefined,
    }, cfg, models_extras);
}

fn buildPrintOpenaiConfig(a: std.mem.Allocator, cfg: *const cli_mod.Config, creds: *const PrintCredentials, settings: *const settings_mod.Settings, models_extras: []const models_mod.Entry) !ProviderInfo {
    if (creds.openai_api_key == null and creds.api_key == null) return error.MissingApiKey;
    const actual_key = creds.openai_api_key orelse creds.api_key;
    const model = cfg.model orelse try a.dupe(u8, settings.default_model_openai);
    return finalize(a, .{
        .provider_name = "openai",
        .api_tag = "openai-chat-completions",
        .model_id = model,
        .api_key = actual_key,
        .auth_token = null,
        .base_url = null,
        .context_window = 1_000_000,
        .max_output = 8192,
        .capabilities = undefined,
    }, cfg, models_extras);
}

fn buildPrintGatewayConfig(a: std.mem.Allocator, cfg: *const cli_mod.Config, environ: std.process.Environ, creds: *const PrintCredentials, auth_state: ?auth_mod.Auth, models_extras: []const models_mod.Entry) !ProviderInfo {
    const gateway_file = if (auth_state) |as| as.get("gateway") else null;
    const base_url_str: ?[]const u8 = cfg.base_url orelse blk: {
        if (environ.getPosix("FRANKY_GATEWAY_URL")) |u| break :blk try a.dupe(u8, u);
        if (environ.getPosix("OPENAI_BASE_URL")) |u| break :blk try a.dupe(u8, u);
        break :blk null;
    };
    const effective_key: ?[]const u8 = cfg.api_key orelse creds.openai_api_key orelse blk: {
        if (environ.getPosix("FRANKY_GATEWAY_TOKEN")) |t| break :blk try a.dupe(u8, t);
        if (gateway_file) |rec| if (rec.api_key) |k| break :blk try a.dupe(u8, k);
        break :blk null;
    };
    const model = cfg.model orelse try a.dupe(u8, "gpt-4o");
    return finalize(a, .{
        .provider_name = "gateway",
        .api_tag = "openai-compatible-gateway",
        .model_id = model,
        .api_key = effective_key,
        .auth_token = cfg.auth_token,
        .base_url = base_url_str,
        .context_window = 1_000_000,
        .max_output = 8192,
        .capabilities = undefined,
    }, cfg, models_extras);
}

fn buildPrintGeminiConfig(a: std.mem.Allocator, cfg: *const cli_mod.Config, creds: *const PrintCredentials, models_extras: []const models_mod.Entry) !ProviderInfo {
    const model = cfg.model orelse try a.dupe(u8, "gemini-2.5-pro");
    const actual_key = creds.gemini_api_key orelse
        if (cfg.api_key) |k| k else null;
    return finalize(a, .{
        .provider_name = "google-gemini",
        .api_tag = "google-gemini",
        .model_id = model,
        .api_key = actual_key,
        .auth_token = creds.gemini_auth_token,
        .base_url = null,
        .context_window = 1_000_000,
        .max_output = 8192,
        .capabilities = undefined,
    }, cfg, models_extras);
}

/// Post-process a `ProviderInfo`: consult the models catalog for
/// the chosen model id, and if a match exists, upgrade the
/// context_window/max_output/capabilities from the Entry. Callers
/// can still override by passing `--context-window` (TODO) etc.
fn finalize(
    arena_alloc: std.mem.Allocator,
    info_in: ProviderInfo,
    cfg: *const cli_mod.Config,
    extras: []const models_mod.Entry,
) !ProviderInfo {
    _ = arena_alloc;
    var info = info_in;
    if (models_mod.lookup(extras, info.model_id)) |entry| {
        info.context_window = entry.context_window;
        info.max_output = entry.max_output;
        info.capabilities = .{
            .vision = entry.capabilities.vision,
            .tool_use = entry.capabilities.tool_use,
            // Thinking stays user-controlled: if the user passed
            // `--thinking <level>` explicitly, light it up even if
            // the catalog says the model doesn't support reasoning
            // (the provider layer will reject gracefully).
            .reasoning = if (cfg.thinking != .off) true else entry.capabilities.reasoning,
            .cache = entry.capabilities.cache,
            .streaming = entry.capabilities.streaming,
        };
    } else {
        // Unknown model id — keep the hardcoded defaults but still
        // honor `--thinking`.
        info.capabilities = .{
            .tool_use = true,
            .reasoning = cfg.thinking != .off,
        };
    }
    return info;
}

/// Compute the path to `auth.json` from `FRANKY_HOME` or `HOME`.
/// Returns a slice allocated on `arena_alloc` or null if neither
/// env var is set.
fn authJsonPath(
    arena_alloc: std.mem.Allocator,
    environ: std.process.Environ,
) !?[]const u8 {
    const franky_home: ?[]const u8 = environ.getPosix("FRANKY_HOME");
    const home: ?[]const u8 = environ.getPosix("HOME");
    return authJsonPathFrom(arena_alloc, franky_home, home);
}

/// Pure-logic variant testable without a real `Environ`. Precedence:
/// `FRANKY_HOME/auth.json` > `HOME/.franky/auth.json` > null.
pub fn authJsonPathFrom(
    arena_alloc: std.mem.Allocator,
    franky_home: ?[]const u8,
    home: ?[]const u8,
) !?[]const u8 {
    if (franky_home) |h| {
        return try std.fs.path.join(arena_alloc, &.{ h, "auth.json" });
    }
    if (home) |h| {
        return try std.fs.path.join(arena_alloc, &.{ h, ".franky", "auth.json" });
    }
    return null;
}

/// Pure-logic variant for `models.json`. Same precedence as
/// `authJsonPathFrom`: `$FRANKY_HOME/models.json` >
/// `$HOME/.franky/models.json` > null (§H.3, v1.5.2).
pub fn modelsJsonPathFrom(
    arena_alloc: std.mem.Allocator,
    franky_home: ?[]const u8,
    home: ?[]const u8,
) !?[]const u8 {
    if (franky_home) |h| {
        return try std.fs.path.join(arena_alloc, &.{ h, "models.json" });
    }
    if (home) |h| {
        return try std.fs.path.join(arena_alloc, &.{ h, ".franky", "models.json" });
    }
    return null;
}

/// Pure-logic variant for `system.md`. Same precedence as
/// `authJsonPathFrom`: `$FRANKY_HOME/system.md` >
/// `$HOME/.franky/system.md` > null (§D, v1.5.2).
pub fn systemMdPathFrom(
    arena_alloc: std.mem.Allocator,
    franky_home: ?[]const u8,
    home: ?[]const u8,
) !?[]const u8 {
    if (franky_home) |h| {
        return try std.fs.path.join(arena_alloc, &.{ h, "system.md" });
    }
    if (home) |h| {
        return try std.fs.path.join(arena_alloc, &.{ h, ".franky", "system.md" });
    }
    return null;
}

// ─── Session state — shared with other modes via session.create ──
//
// The `SessionState` struct and its init/deinit/id/persist methods
// live in `coding/session/create.zig` to avoid duplication across
// mode drivers. Print mode re-exports `ProviderInfo` for the same
// reason.

const SessionState = session_create.SessionState;

// ─── system prompt ───────────────────────────────────────────────

pub const default_system_prompt: []const u8 =
    \\You are franky, an AI coding agent.
    \\
    \\You can read and edit files in the user's workspace, run shell
    \\commands, and search with ls/find/grep. Prefer focused edits over
    \\large rewrites. When asked to change code, first read the relevant
    \\files, then propose and apply minimal diffs.
    \\
    \\If a task needs information you don't have, use your tools to
    \\gather it. Do not guess file contents.
    \\
    \\When a sub-agent reports `ok: true`, trust its result and move on.
    \\Do not re-read files to verify the sub-agent's work — the work is
    \\done. Only re-investigate when the sub-agent reports `ok: false` or
    \\its `final_text` describes a problem. Re-verifying successful
    \\sub-agent runs wastes tokens and tends to revert correct edits.
;

pub fn buildSystemPrompt(allocator: std.mem.Allocator, cfg: *const cli_mod.Config) ![]u8 {
    if (cfg.system_prompt) |s| return try allocator.dupe(u8, s);
    if (cfg.append_system_prompt) |extra| {
        return try std.fmt.allocPrint(allocator, "{s}\n\n{s}", .{ default_system_prompt, extra });
    }
    return try allocator.dupe(u8, default_system_prompt);
}

/// v1.5.2 — io-aware system-prompt loader. Precedence (highest →
/// lowest): `--system-prompt` > `$FRANKY_HOME/system.md` or
/// `$HOME/.franky/system.md` > built-in `default_system_prompt`.
/// `--append-system-prompt` is appended to whichever base won.
/// Missing `system.md` is a silent fallback, not an error.
pub fn buildSystemPromptIo(
    allocator: std.mem.Allocator,
    io: ?std.Io,
    environ: std.process.Environ,
    environ_map: *const std.process.Environ.Map,
    cfg: *const cli_mod.Config,
    memory_context: ?[]const u8,
    mcp_code_mode_active: bool,
) ![]u8 {
    if (cfg.system_prompt) |s| {
        if (!mcp_code_mode_active) return try allocator.dupe(u8, s);
        return try std.fmt.allocPrint(allocator, "{s}\n\nExternal MCP tools are available as Python modules in `.franky/mcp_sdk/`. Use `ls` or `read` on `.franky/mcp_sdk/` to discover functions, then call `code_exec` to orchestrate them in Python. Direct network access is disabled.", .{s});
    }

    // Try the disk template. On any read failure, fall back silently.
    var base: []u8 = undefined;
    var base_owned = true;
    var loaded_from_disk = false;
    if (io) |ioref| {
        const franky_home: ?[]const u8 = environ.getPosix("FRANKY_HOME");
        const home: ?[]const u8 = environ.getPosix("HOME");
        const path = systemMdPathFrom(allocator, franky_home, home) catch null;
        if (path) |p| {
            defer allocator.free(p);
            if (readWholeFileOpt(allocator, ioref, p)) |bytes| {
                base = bytes;
                loaded_from_disk = true;
            }
        }
    }
    if (!loaded_from_disk) {
        base = try allocator.dupe(u8, default_system_prompt);
    }
    defer if (base_owned) allocator.free(base);

    // v2.4.0 — inject the real working directory so the model
    // doesn't hallucinate its own cwd before checking with pwd.
    // Prepend "Current folder: <pwd>" as the very first line.
    if (environ.getPosix("PWD")) |pwd| {
        const trimmed = std.mem.trimEnd(u8, base, &std.ascii.whitespace);
        const inj = try std.fmt.allocPrint(allocator, "Current folder: {s}\n\n{s}", .{ pwd, trimmed });
        allocator.free(base);
        base = inj;
        // base_owned remains true (we just replaced the buffer)
    }

    // v1.24.1 — append a concise subagent hint when we're using
    // the built-in default prompt. Skipped for disk-loaded prompts
    // (operator chose their own wording — don't muck with it).
    // Profile list is interpolated at runtime; falls back to a
    // static placeholder if the lookup fails.
    var with_hint: []u8 = base;
    var hint_owned = false;
    if (!loaded_from_disk) {
        const hint = try buildSubagentHint(allocator, io, environ_map, cfg);
        defer allocator.free(hint);
        if (hint.len > 0) {
            const trimmed = std.mem.trimEnd(u8, base, &std.ascii.whitespace);
            with_hint = try std.fmt.allocPrint(allocator, "{s}\n\n{s}", .{ trimmed, hint });
            hint_owned = true;
        }
    }
    defer if (hint_owned) allocator.free(with_hint);

    // AGENTS.md / CLAUDE.md instructions block (v2.30 design doc).
    // Scanned from workspace at startup; injected after subagent hint,
    // before skills. Skipped when --no-standards suppresses the scan.
    var with_instructions: []u8 = with_hint;
    var instructions_owned = false;
    if (io) |ioref| instructions_block: {
        const pwd = environ.getPosix("PWD");
        const pp = pwd orelse break :instructions_block;
        if (cfg.no_standards) break :instructions_block;
        var state = instructions_mod.InstructionsState.scan(allocator, ioref, pp) catch break :instructions_block;
        defer state.deinit(allocator);
        const block = state.rendered orelse break :instructions_block;
        const trimmed = std.mem.trimEnd(u8, with_hint, &std.ascii.whitespace);
        with_instructions = std.fmt.allocPrint(allocator, "{s}\n\n{s}", .{ trimmed, block }) catch break :instructions_block;
        instructions_owned = true;
    }
    defer if (instructions_owned) allocator.free(with_instructions);

    // Skills layer (§6.1). Each active skill's body is appended
    // verbatim under `## Active skills`. Activation is deterministic:
    // explicit `--skill NAME` and/or `auto_apply` glob match against
    // the workspace tree. Skipped silently when no `io` (pure-logic
    // path used by tests).
    var with_skills: []u8 = with_instructions;
    var skills_owned = false;
    if (io) |ioref| skills_block: {
        const pwd = environ.getPosix("PWD");

        var workspace_skills_root: ?[]u8 = null;
        defer if (workspace_skills_root) |b| allocator.free(b);
        if (pwd) |p| {
            workspace_skills_root = std.fs.path.join(allocator, &.{ p, "skills" }) catch null;
        }

        var user_skills_root: ?[]u8 = null;
        defer if (user_skills_root) |b| allocator.free(b);
        if (environ.getPosix("FRANKY_HOME")) |h| {
            user_skills_root = std.fs.path.join(allocator, &.{ h, "skills" }) catch null;
        } else if (environ.getPosix("HOME")) |h| {
            user_skills_root = std.fs.path.join(allocator, &.{ h, ".franky", "skills" }) catch null;
        }

        var loaded = skills_mod.loadAll(allocator, ioref, .{
            .explicit_root = cfg.skills_path,
            .workspace_root = workspace_skills_root,
            .user_root = user_skills_root,
        }) catch break :skills_block;
        defer {
            for (loaded.items) |*s| s.deinit(allocator);
            loaded.deinit(allocator);
        }
        if (loaded.items.len == 0) break :skills_block;

        var explicit_list: std.ArrayList([]const u8) = .empty;
        defer explicit_list.deinit(allocator);
        if (cfg.skills_select_csv) |csv| {
            var it = std.mem.tokenizeScalar(u8, csv, ',');
            while (it.next()) |tok| {
                const trimmed = std.mem.trim(u8, tok, " \t");
                if (trimmed.len > 0) explicit_list.append(allocator, trimmed) catch break :skills_block;
            }
        }

        var active = skills_mod.selectActive(
            allocator,
            ioref,
            loaded.items,
            pwd,
            explicit_list.items,
        ) catch break :skills_block;
        defer active.deinit(allocator);
        if (active.items.len == 0) break :skills_block;

        const section = skills_mod.renderSection(allocator, loaded.items, active.items) catch break :skills_block;
        defer allocator.free(section);

        const trimmed = std.mem.trimEnd(u8, with_hint, &std.ascii.whitespace);
        with_skills = std.fmt.allocPrint(allocator, "{s}\n\n{s}", .{ trimmed, section }) catch break :skills_block;
        skills_owned = true;
    }
    defer if (skills_owned) allocator.free(with_skills);

    // v2.16 — inject review configuration block when the multimodel-review
    // skill is active and profiles are configured. Append after skills so
    // the model sees both the skill instructions and the config in order.
    var with_review: []u8 = with_skills;
    var review_owned = false;
    if (cfg.review_config_block) |block| {
        if (io) |ioref| review_check: {
            // Check whether multimodel-review is among the loaded (and thus
            // active) skills by scanning the loaded list via a fresh load.
            const pwd = environ.getPosix("PWD");
            var workspace_skills_r: ?[]u8 = null;
            defer if (workspace_skills_r) |b| allocator.free(b);
            if (pwd) |p| {
                workspace_skills_r = std.fs.path.join(allocator, &.{ p, "skills" }) catch null;
            }
            var user_skills_r: ?[]u8 = null;
            defer if (user_skills_r) |b| allocator.free(b);
            if (environ.getPosix("FRANKY_HOME")) |h| {
                user_skills_r = std.fs.path.join(allocator, &.{ h, "skills" }) catch null;
            } else if (environ.getPosix("HOME")) |h| {
                user_skills_r = std.fs.path.join(allocator, &.{ h, ".franky", "skills" }) catch null;
            }
            var loaded = skills_mod.loadAll(allocator, ioref, .{
                .explicit_root = cfg.skills_path,
                .workspace_root = workspace_skills_r,
                .user_root = user_skills_r,
            }) catch break :review_check;
            defer {
                for (loaded.items) |*s| s.deinit(allocator);
                loaded.deinit(allocator);
            }
            const skill_active = for (loaded.items) |s| {
                if (std.mem.eql(u8, s.meta.name, "multimodel-review")) break true;
            } else false;

            if (skill_active) {
                const trimmed = std.mem.trimEnd(u8, with_skills, &std.ascii.whitespace);
                with_review = try std.fmt.allocPrint(
                    allocator,
                    "{s}\n\n{s}\n",
                    .{ trimmed, block },
                );
                review_owned = true;
            }
        }
    }
    defer if (review_owned) allocator.free(with_review);

    // v3.0 — compression hint: tell the LLM about CCR markers
    var with_compression: []u8 = with_review;
    var compression_owned = false;
    if (cfg.compress) {
        const trimmed = std.mem.trimEnd(u8, if (review_owned) with_review else with_skills, &std.ascii.whitespace);
        with_compression = try std.fmt.allocPrint(
            allocator,
            "{s}\n\n## Compression\n\n" ++
                "When tool output contains `<<<ccr:<hash> N_rows_offloaded>>>` markers, " ++
                "the original content was compressed to save context. You can retrieve " ++
                "the full original content by calling the `ccr_retrieve` tool with the " ++
                "hash key. Do NOT guess or hallucinate the content behind a marker — " ++
                "always use the retrieval tool if you need details.\n",
            .{trimmed},
        );
        compression_owned = true;
    }
    defer if (compression_owned) allocator.free(with_compression);

    // v3.2 — memory tools hint: tell the LLM about memory_search and
    // memory_save so new sessions know to search memory. Gated by
    // cfg.memory_enabled (default true; disable via --no-memory or
    // settings.json tools.memory.enabled=false).
    //
    // v3.3 — memory_delete added (agent_memory v0.5.0): the agent can now
    // remove stale/wrong memories by record_id, soft-deleted by default.
    var with_memory: []u8 = with_compression;
    var memory_owned = false;
    if (cfg.memory_enabled) {
        const trimmed = std.mem.trimEnd(u8, if (compression_owned) with_compression else if (review_owned) with_review else with_skills, &std.ascii.whitespace);
        with_memory = try std.fmt.allocPrint(
            allocator,
            "{s}\n\n## Memory Tools\n\n" ++
                "You have access to persistent memory that survives across sessions:\n\n" ++
                "- **memory_search**: Search for relevant memories from previous sessions.\n" ++
                "  Use this when you need to recall user preferences, past decisions, or\n" ++
                "  facts established in earlier conversations. Pass a natural language\n" ++
                "  query; results are ranked by relevance and include an [id: ...] field.\n\n" ++
                "- **memory_save**: Save a fact, decision, preference, or instruction to\n" ++
                "  persistent memory. Only save information that is:\n" ++
                "  - Durable: not one-time or transient\n" ++
                "  - Self-contained: makes sense without conversation context\n" ++
                "  - User or AI centric: the subject is \"User\" or \"AI\"\n\n" ++
                "- **memory_delete**: Delete a memory that is wrong, outdated, or superseded,\n" ++
                "  by the [id: ...] from memory_search. Deletion is soft: the memory stops\n" ++
                "  appearing in search and recall but can be recovered. Never delete\n" ++
                "  a memory just because it is currently not relevant — stale memories are\n" ++
                "  the problem, not topical ones.\n\n" ++
                "- **memory_list**: List existing memories (metadata only: scene_name,\n" ++
                "  created_time, updated_time, metadata_json), newest first. Use this to\n" ++
                "  browse what's already stored before saving duplicates or to audit which\n" ++
                "  memories exist. Unlike memory_search, this does not rank by relevance.\n" ++
                "  Default limit is 100; pass limit=0 to list ALL memories. Large listings\n" ++
                "  are compressed automatically (use ccr_retrieve if you need the full text).\n\n" ++
                "When you finish a task, consider whether anything worth remembering happened.\n" ++
                "If so, save it with memory_save before calling finish_task. Likewise, if you\n" ++
                "notice an existing memory is now wrong or superseded, delete it with\n" ++
                "memory_delete.\n",
            .{trimmed},
        );
        memory_owned = true;
    }
    defer if (memory_owned) allocator.free(with_memory);

    // v3.2 — inject recalled memory context (L1) from previous
    // sessions. The caller (mode driver) builds this via
    // `MemoryState.buildContextBlock()` before calling us, so this fn
    // stays a pure string-composition primitive. When null or memory
    // is disabled, no block is injected.
    var with_recall: []u8 = with_memory;
    var recall_owned = false;
    if (memory_context) |block| {
        const trimmed = std.mem.trimEnd(u8, if (memory_owned) with_memory else if (compression_owned) with_compression else if (review_owned) with_review else with_skills, &std.ascii.whitespace);
        with_recall = try std.fmt.allocPrint(
            allocator,
            "{s}\n\n{s}\n",
            .{ trimmed, block },
        );
        recall_owned = true;
    }
    defer if (recall_owned) allocator.free(with_recall);

    // v3.4 — MCP code mode hint: when `--mcp-code-mode` is active the raw
    // mcp__* schemas are hidden, so tell the model where the Python SDK
    // lives and how to orchestrate calls through code_exec.
    var with_code_mode: []u8 = if (recall_owned) with_recall else if (memory_owned) with_memory else if (compression_owned) with_compression else if (review_owned) with_review else with_skills;
    var code_mode_owned = false;
    if (mcp_code_mode_active) {
        const trimmed = std.mem.trimEnd(u8, with_code_mode, &std.ascii.whitespace);
        with_code_mode = try std.fmt.allocPrint(
            allocator,
            "{s}\n\n## MCP Code Mode\n\n" ++
                "External MCP tools are available as generated Python modules in `.franky/mcp_sdk/`.\n" ++
                "Inspect `.franky/mcp_sdk/__init__.py` and the server module with `read` first.\n" ++
                "Import them as a package, for example: `from mcp_sdk import briefcase` (replace\n" ++
                "`briefcase` with a name exported by `__init__.py`). Do not use top-level imports\n" ++
                "like `import briefcase` or relative imports in the scratch script.\n" ++
                "Call `code_exec` once with the complete Python workflow; do not spend separate\n" ++
                "tool turns just discovering imports or result shapes. Print/inspect the returned\n" ++
                "value before assuming its type or keys, then aggregate and print a compact summary.\n" ++
                "Only stdout returns to you. Direct network access is disabled.\n",
            .{trimmed},
        );
        code_mode_owned = true;
    }
    defer if (code_mode_owned) allocator.free(with_code_mode);

    if (cfg.append_system_prompt) |extra| {
        const trimmed = std.mem.trimEnd(u8, with_code_mode, &std.ascii.whitespace);
        const out = try std.fmt.allocPrint(allocator, "{s}\n\n{s}", .{ trimmed, extra });
        return out;
    }
    if (code_mode_owned) {
        code_mode_owned = false;
        return with_code_mode;
    }
    if (recall_owned) {
        recall_owned = false;
        return with_recall;
    }
    if (memory_owned) {
        memory_owned = false;
        return with_memory;
    }
    if (compression_owned) {
        compression_owned = false;
        return with_compression;
    }
    if (review_owned) {
        review_owned = false;
        return with_review;
    }
    if (skills_owned) {
        skills_owned = false;
        return with_skills;
    }
    if (hint_owned) {
        // Transfer ownership of with_hint to the caller.
        hint_owned = false;
        return with_hint;
    }
    base_owned = false;
    return base;
}

/// v1.24.1 — concise subagent guidance for the system prompt.
/// Empty string when there are no profiles to list (degenerate
/// case — pointless paragraph). Caller frees.
fn buildSubagentHint(
    allocator: std.mem.Allocator,
    io: ?std.Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const cli_mod.Config,
) ![]u8 {
    _ = cfg;
    const ioref = io orelse return try allocator.dupe(u8, "");
    const profile_list = profiles_mod.listProfileNamesCSV(allocator, ioref, environ_map) catch return try allocator.dupe(u8, "");
    defer allocator.free(profile_list);
    if (profile_list.len == 0) return try allocator.dupe(u8, "");
    return try std.fmt.allocPrint(
        allocator,
        "You also have a `subagent` tool that spawns an isolated agent with its own model. Use it for parallel sub-tasks or when a different profile fits the work better — skip it for single tool calls. Profiles: {s}.",
        .{profile_list},
    );
}

// ─── helpers ────────────────────────────────────────────────────

fn fauxShim(ctx: ai.registry.StreamCtx) anyerror!void {
    const faux_ptr: *ai.providers.faux.FauxProvider = @ptrCast(@alignCast(ctx.userdata.?));
    try faux_ptr.runSync(ctx.io, ctx.context, ctx.out);
}

fn writeOut(io: std.Io, s: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &buf);
    w.interface.writeAll(s) catch {};
    w.interface.flush() catch {};
}

pub fn exitWithMessage(io: std.Io, msg: []const u8, code: u8) !void {
    var buf: [1024]u8 = undefined;
    var w = std.Io.File.stderr().writer(io, &buf);
    w.interface.writeAll(msg) catch {};
    w.interface.flush() catch {};
    std.process.exit(code);
}

/// Format a stderr message with `args`, write it, and exit with `code`.
/// Collapses the common `allocPrint+defer free+exitWithMessage` triple.
fn exitFmtErr(
    allocator: std.mem.Allocator,
    io: std.Io,
    comptime fmt: []const u8,
    args: anytype,
    code: u8,
) !void {
    const msg = try std.fmt.allocPrint(allocator, fmt, args);
    defer allocator.free(msg);
    return exitWithMessage(io, msg, code);
}

const mcp_oauth_login_usage =
    \\Usage: franky mcp-oauth-login --mcp-configs FILES <server>
    \\
    \\Run the OAuth 2.1 consent flow for the named MCP server and store
    \\the resulting grant in the token cache, then exit. No session is
    \\started. Use this to warm the cache on a host that has a browser
    \\when the agent itself runs headless (e.g. behind the web proxy).
    \\
    \\  --mcp-configs FILES      Comma-separated MCP config files (JSON
    \\                           with `mcpServers` key). Repeatable.
    \\
    \\The cache directory resolves to $FRANKY_MCP_TOKEN_DIR, else
    \\$FRANKY_HOME/mcp-oauth, else ~/.franky/mcp-oauth.
    \\
;

/// Handle `franky mcp-oauth-login [...]`. Owns its own arena so it
/// doesn't share lifetime with the main `Config`. The consent sink
/// prints the authorization URL to stderr (the user opens it manually
/// or via `open_browser`).
fn runMcpOauthLogin(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *std.process.Environ.Map,
    args: []const []const u8,
) !void {
    {
        const log_level = resolveLogLevelMap(environ_map);
        ai.log.init(io, log_level);
    }
    defer ai.log.deinit();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var config_files: std.ArrayList([]const u8) = .empty;
    var server_name: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--mcp-configs")) {
            i += 1;
            if (i >= args.len) return exitWithMessage(io, "--mcp-configs requires a value\n", 2);
            const paths = franky.coding.mcp.splitCsv(arena, args[i]) catch
                return exitWithMessage(io, "failed to split --mcp-configs\n", 2);
            for (paths) |p| try config_files.append(arena, p);
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            return writeOut(io, mcp_oauth_login_usage);
        } else if (a.len > 0 and a[0] == '-') {
            return exitFmtErr(allocator, io, "unknown flag: {s}\n", .{a}, 2);
        } else {
            if (server_name != null)
                return exitWithMessage(io, "only one server name may be given\n", 2);
            server_name = a;
        }
    }

    const name = server_name orelse
        return exitWithMessage(io, "missing server name; see --help\n", 2);
    if (config_files.items.len == 0)
        return exitWithMessage(io, "no config files; pass --mcp-configs\n", 2);

    const servers = franky.coding.mcp.config.parseConfigs(arena, config_files.items, environ_map, io) catch |err|
        return exitFmtErr(allocator, io, "failed to parse MCP configs: {s}\n", .{@errorName(err)}, 2);

    var target: ?franky.coding.mcp.ServerConfig = null;
    for (servers) |s| {
        if (std.mem.eql(u8, s.name, name)) {
            target = s;
            break;
        }
    }
    const server = target orelse
        return exitFmtErr(allocator, io, "server '{s}' not found in the given config files\n", .{name}, 2);
    if (server.oauth == null)
        return exitFmtErr(allocator, io, "server '{s}' has no \"oauth\" block\n", .{name}, 2);

    const cache_dir = franky.coding.mcp.oauth.resolveCacheDir(arena, environ_map) catch null;

    var io_mut = io;
    const outcome = franky.coding.mcp.oauth.authorize(arena, io, &server, environ_map, cache_dir, .{
        .on_authorization_url = mcpOauthLoginSink,
        .userdata = &io_mut,
        .interactive = true,
    }) catch |err|
        return exitFmtErr(allocator, io, "authorization failed for '{s}': {s}\n", .{ name, @errorName(err) }, 1);

    const msg = try std.fmt.allocPrint(allocator, "franky: cached OAuth grant for MCP server '{s}' (action: {s})\n", .{ name, @tagName(outcome.cache_action) });
    defer allocator.free(msg);
    return writeOut(io, msg);
}

fn mcpOauthLoginSink(
    userdata: ?*anyopaque,
    server_name: []const u8,
    url: []const u8,
    timeout_seconds: u32,
) void {
    const io_ptr: *std.Io = @ptrCast(@alignCast(userdata.?));
    const io = io_ptr.*;
    var buf: [256]u8 = undefined;
    var w = std.Io.File.stderr().writer(io, &buf);
    w.interface.print("franky: authorize MCP server '{s}' (expires in {d}s):\n{s}\n", .{ server_name, timeout_seconds, url }) catch return;
    w.interface.flush() catch return;
}

const update_usage =
    \\Usage: franky update [--check] [--force] [--repo owner/name]
    \\
    \\Replace the running franky binary with the latest GitHub release.
    \\
    \\  --check                Print the latest tag and exit (no replace).
    \\  --force                Replace even when versions match.
    \\  --repo owner/name      Override the GitHub repo. Defaults to
    \\                         $FRANKY_UPDATE_REPO or fr12k/franky.
    \\
    \\Env:
    \\  FRANKY_UPDATE_REPO     owner/name fallback for --repo.
    \\  FRANKY_UPDATE_BASE_URL Override https://api.github.com (tests).
    \\
;

/// Handle `franky update [...]`. Owns its own arena so it doesn't
/// share lifetime with the main `Config`.
fn runUpdate(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *std.process.Environ.Map,
    args: []const []const u8,
) !void {
    // v1.19.0 — init logging early so the update subcommand's
    // log.log(...) calls reach the user (the main dispatch path
    // initialises logging after parsing, but the update subcommand
    // is dispatched before that).
    {
        const log_level = resolveLogLevelMap(environ_map);
        ai.log.init(io, log_level);
    }
    defer ai.log.deinit();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var opts = franky.coding.update.Options{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--check")) {
            opts.dry_run = true;
        } else if (std.mem.eql(u8, a, "--force")) {
            opts.force = true;
        } else if (std.mem.eql(u8, a, "--repo")) {
            i += 1;
            if (i >= args.len) return exitWithMessage(io, "--repo requires a value (owner/name)\n", 2);
            const ok = parseRepoSpec(args[i], &opts);
            if (!ok) return exitWithMessage(io, "--repo expects 'owner/name'\n", 2);
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            return writeOut(io, update_usage);
        } else {
            return exitFmtErr(allocator, io, "unknown flag: {s}\n", .{a}, 2);
        }
    }

    if (!opts.repo_explicit) {
        if (environ_map.get("FRANKY_UPDATE_REPO")) |env_repo| {
            if (!parseRepoSpec(env_repo, &opts)) {
                return exitWithMessage(io, "FRANKY_UPDATE_REPO must be 'owner/name'\n", 2);
            }
        }
    }
    if (environ_map.get("FRANKY_UPDATE_BASE_URL")) |env_base| {
        opts.base_url = env_base;
    }

    const outcome = franky.coding.update.run(arena, io, franky.version, .{
        .force = opts.force,
        .dry_run = opts.dry_run,
        .repo_owner = opts.repo_owner,
        .repo_name = opts.repo_name,
        .repo_explicit = opts.repo_explicit,
        .base_url = opts.base_url,
        .environ_map = environ_map,
    }) catch |err| {
        const reason: []const u8 = switch (err) {
            error.UnsupportedPlatform => "unsupported platform — releases ship only macOS/Linux on amd64/arm64 (+ linux/386)",
            error.HttpFailure => "failed to reach GitHub releases API",
            error.ReleaseApiFailed => "failed to reach GitHub releases API",
            error.ChecksumDownloadFailed => "failed to download checksums.txt from GitHub releases",
            error.BinaryDownloadFailed => "failed to download binary asset from GitHub releases",
            error.ReleaseParseFailed => "could not parse the GitHub releases response",
            error.AssetNotFound => "no matching binary asset in the latest release",
            error.ChecksumMissing => "no checksums.txt asset (or our entry was missing)",
            error.ChecksumMismatch => "checksum mismatch — refusing to replace binary",
            error.ReplaceFailed => "could not replace the running binary (permissions?)",
            error.OutOfMemory => "out of memory",
        };
        return exitFmtErr(allocator, io, "franky update: {s}\n", .{reason}, 1);
    };

    switch (outcome) {
        .up_to_date => |tag| {
            const msg = try std.fmt.allocPrint(allocator, "franky {s} is already up to date (latest: {s})\n", .{ franky.version, tag });
            defer allocator.free(msg);
            return writeOut(io, msg);
        },
        .updated => |u| {
            const verb: []const u8 = if (opts.dry_run) "would update" else "updated";
            const msg = try std.fmt.allocPrint(allocator, "{s} franky {s} -> {s}\n", .{ verb, u.from, u.to });
            defer allocator.free(msg);
            return writeOut(io, msg);
        },
    }
}

fn parseRepoSpec(spec: []const u8, opts: *franky.coding.update.Options) bool {
    const slash = std.mem.indexOfScalar(u8, spec, '/') orelse return false;
    if (slash == 0 or slash == spec.len - 1) return false;
    opts.repo_owner = spec[0..slash];
    opts.repo_name = spec[slash + 1 ..];
    opts.repo_explicit = true;
    return true;
}

fn exitWithMessageErr(allocator: std.mem.Allocator, msg: []const u8, code: u8) noreturn {
    _ = allocator;
    // Use direct posix write since we don't have an io handle here.
    std.debug.print("{s}", .{msg});
    std.process.exit(code);
}

/// Read `path` in full; returns null (not an error) if the file is
/// missing or unreadable. Used for optional disk overlays like
/// `models.json` and `system.md` where "file doesn't exist" is the
/// normal fallback — not an error.
fn readWholeFileOpt(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
) ?[]u8 {
    const cwd = std.Io.Dir.cwd();
    var f = cwd.openFile(io, path, .{}) catch return null;
    defer f.close(io);
    const len = f.length(io) catch return null;
    const buf = allocator.alloc(u8, @intCast(len)) catch return null;
    const n = f.readPositionalAll(io, buf, 0) catch {
        allocator.free(buf);
        return null;
    };
    return buf[0..n];
}

// ─── tests ───────────────────────────────────────────────────────

const testing = std.testing;
const test_h = @import("../../test_helpers.zig");

test "resolveLogLevel: --log-level wins over env vars + verbose" {
    // Pin the precedence ladder for the now-`pub` resolver so a
    // refactor that re-orders the checks gets caught.
    var cfg = try cli_mod.parse(testing.allocator, &.{
        "franky", "--log-level", "trace",
    });
    defer cfg.deinit();
    const env: std.process.Environ = .empty;
    try testing.expectEqual(ai.log.Level.trace, resolveLogLevel(&cfg, env));
}

test "resolveLogLevel: default is warn" {
    var cfg = try cli_mod.parse(testing.allocator, &.{"franky"});
    defer cfg.deinit();
    const env: std.process.Environ = .empty;
    try testing.expectEqual(ai.log.Level.warn, resolveLogLevel(&cfg, env));
}

test "resolveTimeoutsFromMap: defaults match registry when unset" {
    var cfg = try cli_mod.parse(testing.allocator, &.{"franky"});
    defer cfg.deinit();
    var m = std.process.Environ.Map.init(testing.allocator);
    defer m.deinit();
    const t = resolveTimeoutsFromMap(&cfg, &m);
    try testing.expectEqual(@as(u32, 10_000), t.connect_ms);
    try testing.expectEqual(@as(u32, 30_000), t.first_byte_ms);
    try testing.expectEqual(@as(u32, 60_000), t.event_gap_ms);
}

test "resolveMaxTurnsFromMap: returns null when unset (caller uses default)" {
    var cfg = try cli_mod.parse(testing.allocator, &.{"franky"});
    defer cfg.deinit();
    var m = std.process.Environ.Map.init(testing.allocator);
    defer m.deinit();
    try testing.expectEqual(@as(?u32, null), resolveMaxTurnsFromMap(&cfg, &m));
}

test "resolveMaxTurnsFromMap: --max-turns wins over env" {
    var cfg = try cli_mod.parse(testing.allocator, &.{
        "franky", "--max-turns", "200",
    });
    defer cfg.deinit();
    var m = std.process.Environ.Map.init(testing.allocator);
    defer m.deinit();
    try m.put("FRANKY_MAX_TURNS", "5");
    try testing.expectEqual(@as(?u32, 200), resolveMaxTurnsFromMap(&cfg, &m));
}

test "resolveMaxTurnsFromMap: env var applies when CLI flag absent" {
    var cfg = try cli_mod.parse(testing.allocator, &.{"franky"});
    defer cfg.deinit();
    var m = std.process.Environ.Map.init(testing.allocator);
    defer m.deinit();
    try m.put("FRANKY_MAX_TURNS", "120");
    try testing.expectEqual(@as(?u32, 120), resolveMaxTurnsFromMap(&cfg, &m));
}

test "applyMaxTurnsSettingsOverlay: backfills cfg when CLI/profile didn't set it" {
    var cfg = try cli_mod.parse(testing.allocator, &.{"franky"});
    defer cfg.deinit();
    try testing.expectEqual(@as(?u32, null), cfg.max_turns);

    var settings = try settings_mod.defaults(testing.allocator);
    defer settings.deinit();
    settings.max_turns = 75;

    applyMaxTurnsSettingsOverlay(&cfg, &settings);
    try testing.expectEqual(@as(?u32, 75), cfg.max_turns);
}

test "applyMaxTurnsSettingsOverlay: CLI value wins over settings" {
    var cfg = try cli_mod.parse(testing.allocator, &.{ "franky", "--max-turns", "10" });
    defer cfg.deinit();
    try testing.expectEqual(@as(?u32, 10), cfg.max_turns);

    var settings = try settings_mod.defaults(testing.allocator);
    defer settings.deinit();
    settings.max_turns = 200;

    applyMaxTurnsSettingsOverlay(&cfg, &settings);
    try testing.expectEqual(@as(?u32, 10), cfg.max_turns);
}

test "applyMaxTurnsSettingsOverlay: both null leaves cfg null" {
    var cfg = try cli_mod.parse(testing.allocator, &.{"franky"});
    defer cfg.deinit();

    var settings = try settings_mod.defaults(testing.allocator);
    defer settings.deinit();

    applyMaxTurnsSettingsOverlay(&cfg, &settings);
    try testing.expectEqual(@as(?u32, null), cfg.max_turns);
}

test "resolveTimeoutsFromMap: --first-byte-timeout-ms wins over env" {
    var cfg = try cli_mod.parse(testing.allocator, &.{
        "franky", "--first-byte-timeout-ms", "300000",
    });
    defer cfg.deinit();
    var m = std.process.Environ.Map.init(testing.allocator);
    defer m.deinit();
    try m.put("FRANKY_FIRST_BYTE_TIMEOUT_MS", "999");
    const t = resolveTimeoutsFromMap(&cfg, &m);
    try testing.expectEqual(@as(u32, 300_000), t.first_byte_ms);
}

test "resolveTimeoutsFromMap: env var applies when CLI flag absent" {
    var cfg = try cli_mod.parse(testing.allocator, &.{"franky"});
    defer cfg.deinit();
    var m = std.process.Environ.Map.init(testing.allocator);
    defer m.deinit();
    try m.put("FRANKY_FIRST_BYTE_TIMEOUT_MS", "120000");
    const t = resolveTimeoutsFromMap(&cfg, &m);
    try testing.expectEqual(@as(u32, 120_000), t.first_byte_ms);
}

test "resolveTimeoutsFromMap: garbage env value falls back to default" {
    var cfg = try cli_mod.parse(testing.allocator, &.{"franky"});
    defer cfg.deinit();
    var m = std.process.Environ.Map.init(testing.allocator);
    defer m.deinit();
    try m.put("FRANKY_FIRST_BYTE_TIMEOUT_MS", "not-a-number");
    const t = resolveTimeoutsFromMap(&cfg, &m);
    try testing.expectEqual(@as(u32, 30_000), t.first_byte_ms);
}

test "resolveLogFileFromMap: --log-file wins over env" {
    var cfg = try cli_mod.parse(testing.allocator, &.{
        "franky", "--log-file", "/tmp/from-cli.log",
    });
    defer cfg.deinit();
    var m = std.process.Environ.Map.init(testing.allocator);
    defer m.deinit();
    try m.put("FRANKY_LOG_FILE", "/tmp/from-env.log");
    try testing.expectEqualStrings("/tmp/from-cli.log", resolveLogFileFromMap(&cfg, &m).?);
}

test "resolveLogFileFromMap: env applies when CLI flag absent" {
    var cfg = try cli_mod.parse(testing.allocator, &.{"franky"});
    defer cfg.deinit();
    var m = std.process.Environ.Map.init(testing.allocator);
    defer m.deinit();
    try m.put("FRANKY_LOG_FILE", "/tmp/from-env.log");
    try testing.expectEqualStrings("/tmp/from-env.log", resolveLogFileFromMap(&cfg, &m).?);
}

test "resolveLogFileFromMap: nothing set → null" {
    var cfg = try cli_mod.parse(testing.allocator, &.{"franky"});
    defer cfg.deinit();
    var m = std.process.Environ.Map.init(testing.allocator);
    defer m.deinit();
    try testing.expect(resolveLogFileFromMap(&cfg, &m) == null);
}

// v1.18.0 — per-session log path resolution

test "resolveLogPerSessionFromMap: CLI flag turns it on" {
    var cfg = try cli_mod.parse(testing.allocator, &.{ "franky", "--log-per-session" });
    defer cfg.deinit();
    var m = std.process.Environ.Map.init(testing.allocator);
    defer m.deinit();
    try testing.expect(resolveLogPerSessionFromMap(&cfg, &m));
}

test "resolveLogPerSessionFromMap: env var turns it on" {
    var cfg = try cli_mod.parse(testing.allocator, &.{"franky"});
    defer cfg.deinit();
    var m = std.process.Environ.Map.init(testing.allocator);
    defer m.deinit();
    try m.put("FRANKY_LOG_PER_SESSION", "1");
    try testing.expect(resolveLogPerSessionFromMap(&cfg, &m));
}

test "resolveLogPerSessionFromMap: empty env var stays off" {
    var cfg = try cli_mod.parse(testing.allocator, &.{"franky"});
    defer cfg.deinit();
    var m = std.process.Environ.Map.init(testing.allocator);
    defer m.deinit();
    try m.put("FRANKY_LOG_PER_SESSION", "");
    try testing.expect(!resolveLogPerSessionFromMap(&cfg, &m));
}

test "buildPerSessionLogPath: prefers FRANKY_HOME" {
    const gpa = testing.allocator;
    var m = std.process.Environ.Map.init(gpa);
    defer m.deinit();
    try m.put("FRANKY_HOME", "/etc/franky");
    try m.put("HOME", "/home/me");
    const p = (try buildPerSessionLogPath(gpa, &m, "01ABC")).?;
    defer gpa.free(p);
    try testing.expectEqualStrings("/etc/franky/logs/01ABC.log", p);
}

test "buildPerSessionLogPath: falls back to HOME/.franky/logs" {
    const gpa = testing.allocator;
    var m = std.process.Environ.Map.init(gpa);
    defer m.deinit();
    try m.put("HOME", "/home/me");
    const p = (try buildPerSessionLogPath(gpa, &m, "01ABC")).?;
    defer gpa.free(p);
    try testing.expectEqualStrings("/home/me/.franky/logs/01ABC.log", p);
}

test "buildPerSessionLogPath: no HOME → null" {
    const gpa = testing.allocator;
    var m = std.process.Environ.Map.init(gpa);
    defer m.deinit();
    const p = try buildPerSessionLogPath(gpa, &m, "01ABC");
    try testing.expect(p == null);
}

test "isLoopbackBaseUrl: matches loopback hosts" {
    try testing.expect(isLoopbackBaseUrl("http://localhost:11434/v1/messages"));
    try testing.expect(isLoopbackBaseUrl("http://127.0.0.1:11434"));
    try testing.expect(isLoopbackBaseUrl("https://localhost"));
    try testing.expect(isLoopbackBaseUrl("http://[::1]:8000/v1"));
    try testing.expect(isLoopbackBaseUrl("https://[::1]"));
    try testing.expect(isLoopbackBaseUrl("localhost:1234"));
}

test "isLoopbackBaseUrl: rejects non-loopback hosts and lookalikes" {
    try testing.expect(!isLoopbackBaseUrl(null));
    try testing.expect(!isLoopbackBaseUrl(""));
    try testing.expect(!isLoopbackBaseUrl("https://api.anthropic.com"));
    // Don't false-positive on hostnames that contain `localhost`.
    try testing.expect(!isLoopbackBaseUrl("https://localhost-prod.example.com"));
    try testing.expect(!isLoopbackBaseUrl("https://my.localhost.dev"));
}

test "resolveTimeoutsFromMap: loopback base_url bumps first_byte to 10 min" {
    var cfg = try cli_mod.parse(testing.allocator, &.{
        "franky", "--base-url", "http://localhost:11434/v1/messages",
    });
    defer cfg.deinit();
    var m = std.process.Environ.Map.init(testing.allocator);
    defer m.deinit();
    const t = resolveTimeoutsFromMap(&cfg, &m);
    try testing.expectEqual(@as(u32, 600_000), t.first_byte_ms);
}

test "resolveTimeoutsFromMap: explicit flag still wins over loopback bump" {
    var cfg = try cli_mod.parse(testing.allocator, &.{
        "franky",
        "--base-url",
        "http://127.0.0.1:11434",
        "--first-byte-timeout-ms",
        "120000",
    });
    defer cfg.deinit();
    var m = std.process.Environ.Map.init(testing.allocator);
    defer m.deinit();
    const t = resolveTimeoutsFromMap(&cfg, &m);
    try testing.expectEqual(@as(u32, 120_000), t.first_byte_ms);
}

test "resolveTimeoutsFromMap: cloud base_url keeps the 30s default" {
    var cfg = try cli_mod.parse(testing.allocator, &.{
        "franky", "--base-url", "https://api.anthropic.com",
    });
    defer cfg.deinit();
    var m = std.process.Environ.Map.init(testing.allocator);
    defer m.deinit();
    const t = resolveTimeoutsFromMap(&cfg, &m);
    try testing.expectEqual(@as(u32, 30_000), t.first_byte_ms);
}

test "resolveAnthropicAlias maps short names to current ids" {
    try testing.expectEqualStrings("claude-opus-4-6", resolveAnthropicAlias("opus"));
    try testing.expectEqualStrings("claude-opus-4-6", resolveAnthropicAlias("opus-4-6"));
    try testing.expectEqualStrings("claude-opus-4-6", resolveAnthropicAlias("opus-4.6"));
    try testing.expectEqualStrings("claude-opus-4-7", resolveAnthropicAlias("opus-4-7"));
    try testing.expectEqualStrings("claude-sonnet-4-6", resolveAnthropicAlias("sonnet"));
    try testing.expectEqualStrings("claude-haiku-4-5", resolveAnthropicAlias("haiku"));
}

test "resolveAnthropicAlias passes full ids through untouched" {
    try testing.expectEqualStrings("claude-opus-4-6", resolveAnthropicAlias("claude-opus-4-6"));
    try testing.expectEqualStrings("claude-haiku-4-5-20251001", resolveAnthropicAlias("claude-haiku-4-5-20251001"));
    try testing.expectEqualStrings("whatever-custom-id", resolveAnthropicAlias("whatever-custom-id"));
}

// ─── v1.1.0 — provider resolution tests ──────────────────────────

fn makeCfg(
    model: ?[]const u8,
    thinking: ai.types.ThinkingLevel,
    offline: bool,
) !cli_mod.Config {
    var cfg: cli_mod.Config = .{ .arena = std.heap.ArenaAllocator.init(testing.allocator) };
    cfg.model = model;
    cfg.thinking = thinking;
    cfg.offline = offline;
    return cfg;
}

test "finalize: known model pulls context_window + max_output from catalog" {
    var cfg = try makeCfg("claude-sonnet-4-6", .off, false);
    defer cfg.deinit();
    const info_in: ProviderInfo = .{
        .provider_name = "anthropic",
        .api_tag = "anthropic-messages",
        .model_id = "claude-sonnet-4-6",
        .api_key = null,
        .auth_token = null,
        .base_url = null,
        .context_window = 42,
        .max_output = 7,
    };
    const info = try finalize(cfg.arena.allocator(), info_in, &cfg, &.{});
    // Sonnet 4.6 has a 1M context window and 8192 max output.
    try testing.expectEqual(@as(u32, 1_000_000), info.context_window);
    try testing.expectEqual(@as(u32, 8192), info.max_output);
    try testing.expect(info.capabilities.vision);
    try testing.expect(info.capabilities.tool_use);
    try testing.expect(info.capabilities.cache);
}

test "finalize: unknown model keeps defaults, still honors --thinking" {
    var cfg = try makeCfg("no-such-model", .high, false);
    defer cfg.deinit();
    const info_in: ProviderInfo = .{
        .provider_name = "anthropic",
        .api_tag = "anthropic-messages",
        .model_id = "no-such-model",
        .api_key = null,
        .auth_token = null,
        .base_url = null,
        .context_window = default_context_window,
        .max_output = default_max_output,
    };
    const info = try finalize(cfg.arena.allocator(), info_in, &cfg, &.{});
    try testing.expectEqual(default_context_window, info.context_window);
    try testing.expectEqual(default_max_output, info.max_output);
    try testing.expect(info.capabilities.tool_use);
    try testing.expect(info.capabilities.reasoning); // --thinking high
}

test "finalize: --thinking forces reasoning on even for non-reasoning catalog entries" {
    var cfg = try makeCfg("claude-haiku-4-5", .medium, false);
    defer cfg.deinit();
    const info_in: ProviderInfo = .{
        .provider_name = "anthropic",
        .api_tag = "anthropic-messages",
        .model_id = "claude-haiku-4-5",
        .api_key = null,
        .auth_token = null,
        .base_url = null,
        .context_window = default_context_window,
        .max_output = default_max_output,
    };
    const info = try finalize(cfg.arena.allocator(), info_in, &cfg, &.{});
    // Haiku 4.5 has reasoning=false in the catalog; --thinking
    // overrides.
    try testing.expect(info.capabilities.reasoning);
}

test "finalize: --thinking off + catalog.reasoning=true keeps reasoning on" {
    var cfg = try makeCfg("claude-opus-4-7", .off, false);
    defer cfg.deinit();
    const info_in: ProviderInfo = .{
        .provider_name = "anthropic",
        .api_tag = "anthropic-messages",
        .model_id = "claude-opus-4-7",
        .api_key = null,
        .auth_token = null,
        .base_url = null,
        .context_window = default_context_window,
        .max_output = default_max_output,
    };
    const info = try finalize(cfg.arena.allocator(), info_in, &cfg, &.{});
    // Opus 4.7's catalog entry has reasoning=true; no --thinking
    // flag shouldn't clear it.
    try testing.expect(info.capabilities.reasoning);
}

test "resolveProvider (no io): with no creds and no --offline → faux with defaults" {
    var cfg = try makeCfg(null, .off, false);
    defer cfg.deinit();
    const env: std.process.Environ = .empty;
    const info = try resolveProvider(testing.allocator, env, &cfg);
    try testing.expectEqualStrings("faux", info.provider_name);
    try testing.expectEqualStrings("faux", info.api_tag);
    try testing.expectEqualStrings("faux-1", info.model_id);
}

test "resolveProvider (no io): --offline forces faux even with --api-key" {
    var cfg: cli_mod.Config = .{ .arena = std.heap.ArenaAllocator.init(testing.allocator) };
    defer cfg.deinit();
    cfg.api_key = try cfg.arena.allocator().dupe(u8, "sk-test");
    cfg.offline = true;
    const env: std.process.Environ = .empty;
    const info = try resolveProvider(testing.allocator, env, &cfg);
    try testing.expectEqualStrings("faux", info.provider_name);
}

test "resolveProvider (no io): --provider google-gemini + --api-key wires native gemini" {
    var cfg: cli_mod.Config = .{ .arena = std.heap.ArenaAllocator.init(testing.allocator) };
    defer cfg.deinit();
    cfg.provider = try cfg.arena.allocator().dupe(u8, "google-gemini");
    cfg.api_key = try cfg.arena.allocator().dupe(u8, "AIza-test");
    const env: std.process.Environ = .empty;
    const info = try resolveProvider(testing.allocator, env, &cfg);
    try testing.expectEqualStrings("google-gemini", info.provider_name);
    try testing.expectEqualStrings("google-gemini", info.api_tag);
    try testing.expectEqualStrings("gemini-2.5-pro", info.model_id);
    try testing.expectEqualStrings("AIza-test", info.api_key.?);
    try testing.expect(info.auth_token == null);
}

test "resolveProvider (no io): --provider gemini alias also routes to native" {
    var cfg: cli_mod.Config = .{ .arena = std.heap.ArenaAllocator.init(testing.allocator) };
    defer cfg.deinit();
    cfg.provider = try cfg.arena.allocator().dupe(u8, "gemini");
    cfg.api_key = try cfg.arena.allocator().dupe(u8, "AIza-test");
    cfg.model = try cfg.arena.allocator().dupe(u8, "gemini-2.5-flash");
    const env: std.process.Environ = .empty;
    const info = try resolveProvider(testing.allocator, env, &cfg);
    try testing.expectEqualStrings("google-gemini", info.provider_name);
    try testing.expectEqualStrings("gemini-2.5-flash", info.model_id);
}

test "resolveProvider (no io): --provider google-gemini without any credential errors" {
    // resolveProvider calls exitWithMessageErr on missing creds via
    // std.process.exit, so we can't directly catch — instead pin
    // the auto-detection behavior: NO --provider, NO Gemini env →
    // chosen=faux (not google-gemini). Pairs with the full CLI
    // path that does exit on missing creds.
    var cfg = try makeCfg(null, .off, false);
    defer cfg.deinit();
    const env: std.process.Environ = .empty;
    const info = try resolveProvider(testing.allocator, env, &cfg);
    try testing.expectEqualStrings("faux", info.provider_name);
}

test "authJsonPathFrom: FRANKY_HOME takes precedence over HOME" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const path = (try authJsonPathFrom(arena.allocator(), "/fh", "/home/user")).?;
    try testing.expectEqualStrings("/fh/auth.json", path);
}

test "authJsonPathFrom: falls back to $HOME/.franky/auth.json" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const path = (try authJsonPathFrom(arena.allocator(), null, "/home/user")).?;
    try testing.expectEqualStrings("/home/user/.franky/auth.json", path);
}

test "authJsonPathFrom: neither env set → null" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const path = try authJsonPathFrom(arena.allocator(), null, null);
    try testing.expect(path == null);
}

// ─── v1.5.2 — models.json + system.md disk-layer tests ─────────────

test "modelsJsonPathFrom: FRANKY_HOME wins, else HOME/.franky" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("/fh/models.json", (try modelsJsonPathFrom(a, "/fh", "/home/u")).?);
    try testing.expectEqualStrings("/home/u/.franky/models.json", (try modelsJsonPathFrom(a, null, "/home/u")).?);
    try testing.expect((try modelsJsonPathFrom(a, null, null)) == null);
}

test "systemMdPathFrom: FRANKY_HOME wins, else HOME/.franky" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("/fh/system.md", (try systemMdPathFrom(a, "/fh", "/home/u")).?);
    try testing.expectEqualStrings("/home/u/.franky/system.md", (try systemMdPathFrom(a, null, "/home/u")).?);
    try testing.expect((try systemMdPathFrom(a, null, null)) == null);
}

test "finalize: disk-extras shadow built-in catalog on id collision" {
    const gpa = testing.allocator;
    var cfg = try makeCfg("claude-sonnet-4-6", .off, false);
    defer cfg.deinit();

    // Override Sonnet 4.6's context_window to a small sentinel.
    const extras = [_]models_mod.Entry{.{
        .id = "claude-sonnet-4-6",
        .provider = "anthropic",
        .api = "anthropic-messages",
        .display_name = "custom-sonnet",
        .context_window = 42,
        .max_output = 7,
        .capabilities = .{
            .vision = false,
            .tool_use = true,
            .reasoning = false,
            .cache = false,
            .streaming = true,
        },
        .cost = .{},
        .knowledge_cutoff = "",
    }};

    const info_in: ProviderInfo = .{
        .provider_name = "anthropic",
        .api_tag = "anthropic-messages",
        .model_id = "claude-sonnet-4-6",
        .api_key = null,
        .auth_token = null,
        .base_url = null,
        .context_window = default_context_window,
        .max_output = default_max_output,
    };
    const info = try finalize(cfg.arena.allocator(), info_in, &cfg, &extras);
    try testing.expectEqual(@as(u32, 42), info.context_window);
    try testing.expectEqual(@as(u32, 7), info.max_output);
    _ = gpa;
}

test "buildSystemPromptIo: --system-prompt flag beats disk + default" {
    const gpa = testing.allocator;
    var cfg: cli_mod.Config = .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    defer cfg.deinit();
    const explicit = try cfg.arena.allocator().dupe(u8, "you are a test");
    cfg.system_prompt = explicit;

    const env: std.process.Environ = .empty;
    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    const out = try buildSystemPromptIo(gpa, null, env, &env_map, &cfg, null, false);
    defer gpa.free(out);
    try testing.expectEqualStrings("you are a test", out);
}

test "buildSystemPromptIo: missing system.md falls back to default + appends subagent hint" {
    const gpa = testing.allocator;
    var cfg: cli_mod.Config = .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    defer cfg.deinit();

    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();

    // Set up a temp $FRANKY_HOME with a settings.json containing a
    // profile so the subagent hint has something to list. Profiles
    // come exclusively from settings.json (no built-in catalog).
    const ts = ai.stream.nowMillis();
    const dir_path = try std.fmt.allocPrint(gpa, "/tmp/franky-sysprompt-test-{d}", .{ts});
    defer gpa.free(dir_path);
    defer std.Io.Dir.cwd().deleteTree(io, dir_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir_path);
    const settings_path = try std.fs.path.join(gpa, &.{ dir_path, "settings.json" });
    defer gpa.free(settings_path);
    const settings_body =
        \\{
        \\  "profiles": {
        \\    "gemini": {
        \\      "provider": "google-gemini",
        \\      "models": ["gemini-2.5-pro"],
        \\      "api_key_env": "GEMINI_API_KEY"
        \\    }
        \\  }
        \\}
    ;
    var f = try std.Io.Dir.cwd().createFile(io, settings_path, .{});
    {
        var wbuf: [256]u8 = undefined;
        var w = f.writer(io, &wbuf);
        try w.interface.writeAll(settings_body);
        try w.interface.flush();
    }
    f.close(io);

    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    try env_map.put("FRANKY_HOME", dir_path);
    const env: std.process.Environ = .empty;
    const out = try buildSystemPromptIo(gpa, io, env, &env_map, &cfg, null, false);
    defer gpa.free(out);
    // Default prompt body is preserved verbatim at the start.
    try testing.expect(std.mem.startsWith(u8, out, default_system_prompt));
    // v1.24.1 — subagent hint is appended with the profile catalog.
    try testing.expect(std.mem.indexOf(u8, out, "subagent") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Profiles:") != null);
    // The user-defined profile name should appear.
    try testing.expect(std.mem.indexOf(u8, out, "gemini") != null);
    // v1.26.5 — trust-the-subagent nudge. The prompt instructs the
    // model not to re-verify successful sub-agent runs, since real
    // incidents have shown re-verification spirals where the parent
    // agent reverts a sub-agent's correct edits.
    try testing.expect(std.mem.indexOf(u8, out, "ok: true") != null);
    try testing.expect(std.mem.indexOf(u8, out, "trust") != null);
}

test "buildSystemPromptIo: --skill NAME injects body under Active skills (§6.1)" {
    const gpa = testing.allocator;
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();

    // Stage a tiny skill in a tmp dir.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(root);

    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, root) catch {};
    {
        const path = try std.fmt.allocPrint(gpa, "{s}/demo.md", .{root});
        defer gpa.free(path);
        var f = try cwd.createFile(io, path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io,
            \\---
            \\name: demo
            \\description: a demo skill
            \\---
            \\WORKSPACE-SPECIFIC GUIDANCE GOES HERE
            \\
        );
    }

    var cfg: cli_mod.Config = .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    defer cfg.deinit();
    cfg.skills_path = try cfg.arena.allocator().dupe(u8, root);
    cfg.skills_select_csv = try cfg.arena.allocator().dupe(u8, "demo");

    const env: std.process.Environ = .empty;
    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    const out = try buildSystemPromptIo(gpa, io, env, &env_map, &cfg, null, false);
    defer gpa.free(out);

    try testing.expect(std.mem.indexOf(u8, out, "## Active skills") != null);
    try testing.expect(std.mem.indexOf(u8, out, "### demo") != null);
    try testing.expect(std.mem.indexOf(u8, out, "WORKSPACE-SPECIFIC GUIDANCE") != null);
}

test "buildSystemPromptIo: skill stays out when not selected and no auto_apply (§6.1)" {
    const gpa = testing.allocator;
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(root);

    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, root) catch {};
    {
        const path = try std.fmt.allocPrint(gpa, "{s}/idle.md", .{root});
        defer gpa.free(path);
        var f = try cwd.createFile(io, path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io,
            \\---
            \\name: idle
            \\description: should never auto-apply
            \\---
            \\IDLE BODY MUST NOT APPEAR
            \\
        );
    }

    var cfg: cli_mod.Config = .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    defer cfg.deinit();
    cfg.skills_path = try cfg.arena.allocator().dupe(u8, root);
    // No skills_select_csv, no auto_apply on the skill → inactive.

    const env: std.process.Environ = .empty;
    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    const out = try buildSystemPromptIo(gpa, io, env, &env_map, &cfg, null, false);
    defer gpa.free(out);

    try testing.expect(std.mem.indexOf(u8, out, "Active skills") == null);
    try testing.expect(std.mem.indexOf(u8, out, "IDLE BODY") == null);
}

// ─── v1.19.0 — settings-layer overlay helper tests ──────────────────

test "applyBashSettingsOverlay: copies timeoutMs onto bash_state" {
    var state = tools_mod.bash.SessionBashState.init(testing.allocator);
    defer state.deinit();

    var settings = try settings_mod.defaults(testing.allocator);
    defer settings.deinit();
    settings.bash_timeout_ms = 30_000;

    applyBashSettingsOverlay(&state, &settings);
    try testing.expectEqual(@as(?u64, 30_000), state.default_timeout_ms_override);
    try testing.expectEqual(@as(u64, 30_000), state.defaultTimeoutMs());
}

test "applyBashSettingsOverlay: null setting leaves override unset" {
    var state = tools_mod.bash.SessionBashState.init(testing.allocator);
    defer state.deinit();

    var settings = try settings_mod.defaults(testing.allocator);
    defer settings.deinit();
    // settings.bash_timeout_ms stays null

    applyBashSettingsOverlay(&state, &settings);
    try testing.expectEqual(@as(?u64, null), state.default_timeout_ms_override);
}

test "applyReadSettingsOverlay: copies maxBytes onto read_ctx" {
    var ctx: tools_mod.read.ReadCtx = .{};
    var settings = try settings_mod.defaults(testing.allocator);
    defer settings.deinit();
    settings.read_max_bytes = 1024;
    applyReadSettingsOverlay(&ctx, &settings);
    try testing.expectEqual(@as(?usize, 1024), ctx.max_bytes_without_limit_override);
    try testing.expectEqual(@as(usize, 1024), ctx.effectiveMaxBytes());
}

test "applyPermissionsSettingsOverlay: pre-seeds Store from arrays + scalars" {
    var store = permissions_mod.Store.init(testing.allocator);
    defer store.deinit();

    var settings = try settings_mod.defaults(testing.allocator);
    defer settings.deinit();
    settings.permissions_ask_all = true;
    settings.permissions_yes_to_all = true;
    settings.permissions_always_allow_tools = try testing.allocator.alloc([]const u8, 1);
    settings.permissions_always_allow_tools[0] = try testing.allocator.dupe(u8, "read");
    settings.permissions_always_deny_bash = try testing.allocator.alloc([]const u8, 1);
    settings.permissions_always_deny_bash[0] = try testing.allocator.dupe(u8, "rm");

    try applyPermissionsSettingsOverlay(&store, &settings);
    try testing.expect(store.ask_all);
    try testing.expect(store.yes_to_all);
    try testing.expectEqual(permissions_mod.Decision.auto_allow, store.check("read", "{}"));
    try testing.expectEqual(permissions_mod.Decision.auto_deny, store.check("bash", "{\"command\":\"rm -rf /\"}"));
}

test "resolvePromptsDefault: CLI wins; settings only when CLI is off" {
    var cfg: cli_mod.Config = .{ .arena = std.heap.ArenaAllocator.init(testing.allocator) };
    defer cfg.deinit();
    var settings = try settings_mod.defaults(testing.allocator);
    defer settings.deinit();

    // Both off → false.
    try testing.expect(!resolvePromptsDefault(&cfg, &settings));

    // Settings on, CLI off → true.
    settings.prompts_default = true;
    try testing.expect(resolvePromptsDefault(&cfg, &settings));

    // CLI on, settings off → true (CLI wins).
    settings.prompts_default = false;
    cfg.prompts = true;
    try testing.expect(resolvePromptsDefault(&cfg, &settings));

    // CLI on, settings on → true.
    settings.prompts_default = true;
    try testing.expect(resolvePromptsDefault(&cfg, &settings));
}

test "loadImageBlocks: loads + base64-encodes a file image" {
    // Write a tiny temp file with a .png extension.
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(root);

    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, root) catch {};
    const path = try std.fmt.allocPrint(gpa, "{s}/test.png", .{root});
    defer gpa.free(path);
    {
        var f = try cwd.createFile(io, path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, &.{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a });
    }

    // Build a minimal config pointing at the temp file.
    var cfg: cli_mod.Config = .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    defer cfg.deinit();
    const a = cfg.arena.allocator();
    const imgs = try a.alloc([]const u8, 1);
    imgs[0] = try a.dupe(u8, path);
    cfg.images = imgs;

    var blocks: std.ArrayList(ai.types.ContentBlock) = .empty;
    defer {
        for (blocks.items) |cb| cb.deinit(gpa);
        blocks.deinit(gpa);
    }
    try loadImageBlocks(gpa, io, &cfg, 1024, &blocks);
    try testing.expectEqual(@as(usize, 1), blocks.items.len);
    try testing.expect(blocks.items[0] == .image);
    try testing.expectEqualStrings("image/png", blocks.items[0].image.mime_type);
    // base64 of the 8 PNG header bytes.
    try testing.expectEqualStrings("iVBORw0KGgo=", blocks.items[0].image.data);
}

test "loadImageBlocks: rejects oversize image" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(root);

    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, root) catch {};
    const path = try std.fmt.allocPrint(gpa, "{s}/big.png", .{root});
    defer gpa.free(path);
    {
        var f = try cwd.createFile(io, path, .{});
        defer f.close(io);
        var big_buf: [16]u8 = undefined;
        @memset(&big_buf, 0x89);
        try f.writeStreamingAll(io, &big_buf);
    }

    var cfg: cli_mod.Config = .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    defer cfg.deinit();
    const a = cfg.arena.allocator();
    const imgs = try a.alloc([]const u8, 1);
    imgs[0] = try a.dupe(u8, path);
    cfg.images = imgs;

    var blocks: std.ArrayList(ai.types.ContentBlock) = .empty;
    defer blocks.deinit(gpa);
    // max_bytes=4 but file is 16 → PayloadTooLarge.
    try testing.expectError(error.PayloadTooLarge, loadImageBlocks(gpa, io, &cfg, 4, &blocks));
}
