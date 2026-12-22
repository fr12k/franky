//! Unified config resolver — v2.22 design.
//!
//! Single entry point `resolve()` that the four mode entry points
//! (print, rpc, proxy) call with their CLI config and
//! get back a fully-resolved, ready-to-use `ResolvedConfig` bundle.
//!
//! The resolver is the **only** place where layering precedence is
//! implemented. Changing precedence, adding a source, or adding a
//! field touches exactly one file.
//!
//! ## Lifecycle
//!
//! 1. Caller parses CLI args into `cli.Config`.
//! 2. Caller applies `--profile` (profiles_mod.applyProfile).
//! 3. Caller resolves log level + inits logger.
//! 4. Caller calls `config.resolve()` to get `ResolvedConfig`.
//! 5. Caller uses the resolved config directly — no per-mode merge.
//! 6. Caller calls `ResolvedConfig.deinit()` when done.

const std = @import("std");
const franky = @import("../root.zig");
const ai = franky.ai;
const agent = franky.agent;
const at = agent.types;
const tools_mod = franky.coding.tools;
const cli_mod = franky.coding.cli;
const settings_mod = franky.coding.settings;
const auth_mod = franky.coding.auth;
const models_mod = franky.coding.models;
const role_mod = franky.coding.role;
const permissions_mod = franky.coding.permissions;
const auto_mode_mod = franky.coding.security.auto_mode;
const skills_mod = franky.coding.skills;
const extensions_mod = franky.coding.extensions;
const ext_catalog = franky.coding.extensions_builtin.catalog;
const compression_mod = franky.coding.compression;
const memory_mod = franky.coding.memory;
const memory_guard_mod = franky.agent.guardrails;
const mcp_mod = franky.coding.mcp;
const mcp_sdk_mod = franky.coding.mcp_sdk;
const mcp_bridge_mod = franky.coding.mcp_bridge;

/// Error set for config resolution.
pub const ResolveError = error{
    MissingApiKey,
    UnknownProvider,
    ProfileNotFound,
    MalformedProfile,
    MalformedSettings,
    UnknownRole,
    UnknownThinkingLevel,
    UnknownMode,
    UnresolvedConfig,
} || std.mem.Allocator.Error || std.Io.File.WriteError;

// ─── ResolvedConfig ──────────────────────────────────────────────

pub const ResolvedConfig = struct {
    // ── Provider (resolved) ───────────────────────────────────────
    provider_name: []const u8,
    model_id: []const u8,
    api_key: ?[]const u8,
    auth_token: ?[]const u8,
    api_tag: []const u8,
    base_url: ?[]const u8,
    thinking_level: ai.types.ThinkingLevel,
    context_window: u32,
    max_output: u32,
    capabilities: ai.types.Capabilities,
    /// Per-provider timeout overrides (from profile or env)
    connect_timeout_ms: u64,
    upload_timeout_ms: u64,
    first_byte_timeout_ms: u64,
    event_gap_timeout_ms: u64,
    /// Text-tool-call-fallback flag (default false)
    text_tool_call_fallback: bool,
    /// v3.0 — when > 0, only the N most recent tool results carry full
    /// content to the LLM; older ones are replaced with a compact
    /// placeholder.
    max_full_tool_results: u32 = 0,
    registry: ai.registry.Registry,
    faux_provider: *ai.providers.faux.FauxProvider,

    // ── Tool set (filtered by role + tools_filter, merged with extensions) ─
    active_tool_set: ?*at.ActiveToolSet = null,
    tools: []const at.AgentTool,

    // ── Permission store ──────────────────────────────────────────
    permission_store: *permissions_mod.Store,
    session_gates: *permissions_mod.SessionGates,

    // ── Preset registry ──────────────────────────────────────────
    // Heap-allocated on the resolver arena so its address is stable
    // for the lifetime of the `subagent.Ctx.presets` pointer. A by-value
    // field would copy the `StringArrayHashMapUnmanaged` header
    // (bytes/len/capacity) but `Ctx.presets` would point at a `resolve()`
    // stack local that dangles after `resolve()` returns — the subagent
    // tool then reads freed stack memory and panics inside
    // `MultiArrayList.slice().items()` (`@alignCast` on a garbage
    // `bytes` pointer, "incorrect alignment"). Mirrors proxy/rpc.
    preset_registry: *tools_mod.subagent.PresetRegistry,

    // ── Extension manager ────────────────────────────────────────
    ext_manager: extensions_mod.Manager,

    // ── Skills ───────────────────────────────────────────────────
    skills: SkillsState,

    // ── Guardrails (per-mode wiring differs slightly) ────────────
    guardrail_state: *agent.guardrails.GuardrailState,

    // ── Settings overlay values ──────────────────────────────────
    bash_default_timeout_ms: ?u64,
    read_max_bytes_without_limit: ?usize,
    retry_policy: ai.retry.Policy,
    max_turns: u32,
    prompts_enabled: bool,

    // ── Workspace ────────────────────────────────────────────────
    workspace: ?*tools_mod.workspace.Workspace,

    // ── Bash state (arena-allocated, address stable) ─────────────
    bash_state: *tools_mod.bash.SessionBashState,

    // ── Read ctx (arena-allocated, address stable) ───────────────
    read_ctx: *tools_mod.read.ReadCtx,

    // ── Subagent context ─────────────────────────────────────────
    subagent_ctx: *tools_mod.subagent.Ctx,

    // ── Logging ─────────────────────────────────────────────────
    log_level: ai.log.Level,
    log_file: ?[]const u8,
    http_trace_dir: ?[]const u8,
    log_per_session: bool,

    // ── OpenRouter app-attribution ──────────────────────────────
    /// Resolved `StreamOptions.Header` slice for OpenRouter attribution
    /// (`HTTP-Referer` / `X-OpenRouter-Title` / optional
    /// `X-OpenRouter-Categories`). Null when the resolved `base_url` is
    /// not an OpenRouter endpoint — so non-OpenRouter providers get no
    /// attribution metadata on the wire. Arena-allocated; lifetime tied
    /// to the config arena. Wired into every mode's `stream_options`.
    attribution_headers: ?[]const ai.registry.StreamOptions.Header,

    // ── Startup warnings ─────────────────────────────────────────
    /// Messages printed to stderr once at startup (tool install hints, etc).
    startup_warnings: []const []const u8 = &.{},

    // ── Role gate ────────────────────────────────────────────────
    role_gate: *role_mod.RoleGate,
    active_role: role_mod.Role,

    // ── Pre-rendered review config block ─────────────────────────
    review_config_block: ?[]const u8,

    // ── Compression config ────────────────────────────────────────
    compression: compression_mod.CompressionConfig,

    // ── Memory (v3.2) ──────────────────────────────────────────────
    /// Memory state owning the SQLite store. `null` when memory is
    /// disabled (--no-memory) or the store failed to open (degraded
    /// mode — tools are still registered but no-op). Owned by the
    /// resolver arena's allocator; deinit'd in `deinit`.
    memory_state: ?*memory_mod.MemoryState = null,
    /// Memory guardrail (nudge). `null` when `--memory-nudge` is off
    /// or memory is disabled. Owned by the resolver arena.
    memory_guardrail: ?*memory_guard_mod.MemoryGuardrail = null,
    /// Whether the memory nudge is enabled (mirrors cfg.memory_nudge
    /// after settings overlay). Mode drivers use this to set the
    /// guardrail pointer on their GuardrailState.
    memory_nudge_enabled: bool = false,

    // ── MCP client (v0.30.0) ────────────────────────────────────
    /// MCP client state holding tool contexts for externally-proxied
    /// tools. `null` when `--mcp-configs` is not set or no servers
    /// were configured. Owned by the resolver arena.
    mcp_client: ?*mcp_mod.McpClient = null,

    // ── MCP code mode (--mcp-code-mode) ───────────────────────────
    /// UDS bridge serving the sandboxed `code_exec` subprocess. Non-null
    /// only when `--mcp-code-mode` is active AND at least one MCP server
    /// was discovered. Owned by the resolver arena; the bridge thread is
    /// started by the mode driver via `ensureBridgeThread`.
    mcp_bridge: ?*mcp_bridge_mod.McpBridge = null,
    /// Context backing the `code_exec` tool (same lifetime as the bridge).
    mcp_code_exec_ctx: ?*tools_mod.code_exec.CodeExecCtx = null,
    /// True only when code mode successfully generated the SDK and
    /// installed `code_exec`; used to gate its system-prompt hint.
    mcp_code_mode_active: bool = false,
    /// When true (via `--tool-search=on`), MCP tools (`mcp__*`) are
    /// marked `defer_loading=true` and the `tool_search` tool is added
    /// to the tool set. Deferred tool names appear in the system prompt;
    /// the model loads them on demand via `tool_search`.
    tool_search_enabled: bool = false,

    // ── Arena ────────────────────────────────────────────────────
    /// Everything that outlives `resolve()` is allocated on this arena.
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *ResolvedConfig) void {
        // Free arena-owned slices before deiniting arena.
        const a = self.arena.allocator();
        if (self.active_tool_set) |active| active.deinit();
        // Tools slice is arena-allocated.
        // Bash state owns its cwd tracking etc.
        self.bash_state.deinit();
        a.destroy(self.bash_state);
        if (self.workspace) |ws| a.destroy(ws);
        a.destroy(self.read_ctx);
        a.destroy(self.subagent_ctx);
        // MCP code-mode bridge: shut down listener + remove socket, then
        // free the code_exec ctx (both arena-allocated; bridge deinit also
        // destroys its own struct).
        if (self.mcp_bridge) |b| b.deinitSelf();
        if (self.mcp_code_exec_ctx) |c| a.destroy(c);
        // Guardrail state owns its sub-structures.
        self.guardrail_state.deinit();
        a.destroy(self.guardrail_state);
        // v3.2 — memory state + guardrail.
        if (self.memory_state) |ms| {
            ms.deinit();
            a.destroy(ms);
        }
        if (self.memory_guardrail) |mg| a.destroy(mg);
        // Extension manager deinits its extensions.
        self.ext_manager.deinit();
        // Preset registry: the wrapper struct is arena-allocated
        // (freed by `arena.deinit` below), but the map's internal
        // allocation used the PARENT allocator, so `deinit` frees it
        // correctly. Do NOT `a.destroy` — the struct is arena-owned.
        self.preset_registry.deinit();
        // Permission store deinits its internal maps.
        self.permission_store.deinit();
        a.destroy(self.permission_store);
        a.destroy(self.session_gates);
        a.destroy(self.role_gate);
        // Registry deinits its entries; faux provider owns any seeded scripts.
        self.faux_provider.deinit();
        a.destroy(self.faux_provider);
        self.registry.deinit();
        // Skills state.
        if (self.skills.owned) {
            for (self.skills.skills.items) |*s| s.deinit(a);
            self.skills.skills.deinit(a);
        }
        // Free everything on the resolver arena.
        self.arena.deinit();
    }

    /// Validate that `resolve()` produced a usable config bundle.
    /// Call this before starting the agent loop to catch wiring
    /// errors at startup rather than as a use-after-free mid-loop.
    ///
    /// The raw pointers in `ResolvedConfig` (`permission_store`,
    /// `session_gates`, `guardrail_state`, `subagent_ctx`, etc.)
    /// are non-optional `*T` types — Zig's type system guarantees
    /// they are non-null once `resolve()` returns. This method
    /// checks the things the type system *can't* guarantee: that
    /// the tools slice is populated (unless `full` role), the
    /// provider was resolved, and the registry has at least one
    /// entry. The mode driver is responsible for keeping
    /// `ResolvedConfig` alive until the loop terminates and
    /// calling `deinit()` only after.
    pub fn validate(self: *const ResolvedConfig) error{UnresolvedConfig}!void {
        // Tools may be empty only in `full` role (no filtering).
        if (self.tools.len == 0 and !self.active_role.atLeast(.full)) return error.UnresolvedConfig;
        // Provider must have been resolved.
        if (self.provider_name.len == 0) return error.UnresolvedConfig;
        if (self.model_id.len == 0) return error.UnresolvedConfig;
        // Registry must have at least the faux provider.
        if (self.registry.entries.items.len == 0) return error.UnresolvedConfig;
        // tool-search and mcp-code-mode are mutually exclusive.
        if (self.tool_search_enabled and self.mcp_code_mode_active) {
            return error.UnresolvedConfig;
        }
    }
};

/// Skills loading state, owned by the resolver arena.
pub const SkillsState = struct {
    /// If true, `skills` and `active` need deinit.
    owned: bool,
    skills: std.ArrayList(skills_mod.Skill),
    active: std.ArrayList(usize),
};

// ─── Env-var resolution table ───────────────────────────────────

/// Describes one env var that maps to a `cli.Config` field.
/// The comptime loop in `resolve` iterates this table and sets
/// the field when it is still at its default value.
/// Apply env-var overrides onto `cfg` for fields still at default.
/// Each env var is checked individually (no comptime reflection —
/// inline-for over a table with runtime control flow doesn't
/// suspend cleanly).
pub fn applyEnvOverrides(cfg: *cli_mod.Config, map: *const std.process.Environ.Map) void {
    // Process each env var entry individually (no inline for with runtime control flow).
    {
        if (map.get("FRANKY_LOG")) |val| {
            if (cfg.log_level == null) cfg.log_level = cfg.arena.allocator().dupe(u8, val) catch null;
        }
    }
    {
        if (map.get("FRANKY_LOG_FILE")) |val| {
            if (cfg.log_file == null) cfg.log_file = cfg.arena.allocator().dupe(u8, val) catch null;
        }
    }
    {
        if (map.get("FRANKY_LOG_PER_SESSION")) |val| {
            if (!cfg.log_per_session) cfg.log_per_session = val.len > 0;
        }
    }
    {
        if (map.get("FRANKY_MAX_TURNS")) |val| {
            if (cfg.max_turns == null) cfg.max_turns = std.fmt.parseInt(u32, val, 10) catch null;
        }
    }
    {
        if (map.get("FRANKY_HTTP_TRACE_DIR")) |val| {
            if (cfg.http_trace_dir == null) cfg.http_trace_dir = cfg.arena.allocator().dupe(u8, val) catch null;
        }
    }
    {
        if (map.get("FRANKY_HTTP_REFERER")) |val| {
            if (cfg.http_referer == null) cfg.http_referer = cfg.arena.allocator().dupe(u8, val) catch null;
        }
    }
    {
        if (map.get("FRANKY_OPENROUTER_TITLE")) |val| {
            if (cfg.openrouter_title == null) cfg.openrouter_title = cfg.arena.allocator().dupe(u8, val) catch null;
        }
    }
    {
        if (map.get("FRANKY_OPENROUTER_CATEGORIES")) |val| {
            if (cfg.openrouter_categories == null) cfg.openrouter_categories = cfg.arena.allocator().dupe(u8, val) catch null;
        }
    }
    {
        if (map.get("FRANKY_CONNECT_TIMEOUT_MS")) |val| {
            if (cfg.connect_timeout_ms == null) cfg.connect_timeout_ms = std.fmt.parseInt(u32, val, 10) catch null;
        }
    }
    {
        if (map.get("FRANKY_UPLOAD_TIMEOUT_MS")) |val| {
            if (cfg.upload_timeout_ms == null) cfg.upload_timeout_ms = std.fmt.parseInt(u32, val, 10) catch null;
        }
    }
    {
        if (map.get("FRANKY_FIRST_BYTE_TIMEOUT_MS")) |val| {
            if (cfg.first_byte_timeout_ms == null) cfg.first_byte_timeout_ms = std.fmt.parseInt(u32, val, 10) catch null;
        }
    }
    {
        if (map.get("FRANKY_EVENT_GAP_TIMEOUT_MS")) |val| {
            if (cfg.event_gap_timeout_ms == null) cfg.event_gap_timeout_ms = std.fmt.parseInt(u32, val, 10) catch null;
        }
    }
    {
        if (map.get("FRANKY_MCP_CODE_MODE")) |val| {
            if (!cfg.mcp_code_mode) cfg.mcp_code_mode = val.len > 0;
        }
    }
    {
        if (map.get("FRANKY_TOOL_SEARCH")) |val| {
            if (!cfg.tool_search_explicit) cfg.tool_search = val.len > 0;
        }
    }
}

// ─── Log level resolution ───────────────────────────────────────

/// Extract the bare global level from a spec that may contain
/// comma-separated `scope:level` entries. Returns null when the
/// input is only scope overrides with no global level.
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

/// Resolve log level from CLI config and environ.
/// Precedence: CLI --log-level > FRANKY_LOG > FRANKY_DEBUG > --verbose > .warn
pub fn resolveLogLevel(cfg: *const cli_mod.Config, map: *const std.process.Environ.Map) ai.log.Level {
    // 1. Explicit CLI flag wins (extract global level from compound spec).
    if (cfg.log_level) |s| {
        if (extractGlobalLevel(s)) |l| return l;
        if (ai.log.Level.fromString(s)) |l| return l; // backward compat
    }
    // 2. FRANKY_LOG env var.
    if (map.get("FRANKY_LOG")) |s| {
        if (extractGlobalLevel(s)) |l| return l;
        if (ai.log.Level.fromString(s)) |l| return l;
    }
    // 3. FRANKY_DEBUG=1 → debug.
    if (map.get("FRANKY_DEBUG")) |v| {
        if (v.len > 0 and v[0] != '0') return .debug;
    }
    // 4. --verbose → info.
    if (cfg.verbose) return .info;
    // 5. Default: warnings and errors only.
    return .warn;
}

/// Resolve log file destination.
/// Precedence: --log-file > FRANKY_LOG_FILE > null.
pub fn resolveLogFile(cfg: *const cli_mod.Config, map: *const std.process.Environ.Map) ?[]const u8 {
    if (cfg.log_file) |p| if (p.len > 0) return p;
    if (map.get("FRANKY_LOG_FILE")) |p| if (p.len > 0) return p;
    return null;
}

/// Resolve --log-per-session flag.
pub fn resolveLogPerSession(cfg: *const cli_mod.Config, map: *const std.process.Environ.Map) bool {
    if (cfg.log_per_session) return true;
    if (map.get("FRANKY_LOG_PER_SESSION")) |v| if (v.len > 0) return true;
    return false;
}

/// Resolve --http-trace-dir.
pub fn resolveHttpTraceDir(cfg: *const cli_mod.Config, map: *const std.process.Environ.Map) ?[]const u8 {
    if (cfg.http_trace_dir) |p| if (p.len > 0) return p;
    if (map.get("FRANKY_HTTP_TRACE_DIR")) |p| if (p.len > 0) return p;
    return null;
}

// ─── Timeouts resolution ────────────────────────────────────────

/// Resolve provider timeouts from CLI config and env map.
/// Precedence per field: CLI flag → env var → autodetected default.
pub fn resolveTimeouts(
    cfg: *const cli_mod.Config,
    map: *const std.process.Environ.Map,
) ai.registry.Timeouts {
    var t: ai.registry.Timeouts = .{};
    if (isLoopbackBaseUrl(cfg.base_url)) t.first_byte_ms = 600_000;

    if (cfg.connect_timeout_ms) |v| t.connect_ms = v else if (parseEnvMapU32(map, "FRANKY_CONNECT_TIMEOUT_MS")) |v| t.connect_ms = v;
    if (cfg.upload_timeout_ms) |v| t.upload_ms = v else if (parseEnvMapU32(map, "FRANKY_UPLOAD_TIMEOUT_MS")) |v| t.upload_ms = v;
    if (cfg.first_byte_timeout_ms) |v| t.first_byte_ms = v else if (parseEnvMapU32(map, "FRANKY_FIRST_BYTE_TIMEOUT_MS")) |v| t.first_byte_ms = v;
    if (cfg.event_gap_timeout_ms) |v| t.event_gap_ms = v else if (parseEnvMapU32(map, "FRANKY_EVENT_GAP_TIMEOUT_MS")) |v| t.event_gap_ms = v;
    return t;
}

fn parseEnvMapU32(map: *const std.process.Environ.Map, key: []const u8) ?u32 {
    const v = map.get(key) orelse return null;
    return std.fmt.parseInt(u32, v, 10) catch null;
}

/// True when `base_url` parses to a loopback host.
pub fn isLoopbackBaseUrl(maybe_url: ?[]const u8) bool {
    const url = maybe_url orelse return false;
    const after_scheme = blk: {
        if (std.mem.indexOf(u8, url, "://")) |i| break :blk url[i + 3 ..];
        break :blk url;
    };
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

// ─── Settings overlay helpers ───────────────────────────────────

/// Load layered settings.json (project → user) using the same
/// path resolution as provider resolution. Returns the fresh
/// `Settings` so callers can apply overlays.
/// Failure modes: a malformed JSON layer surfaces as
/// `SettingsError.MalformedJson`; returns built-in defaults so a
/// bad file can't abort startup.
pub fn loadSettings(
    allocator: std.mem.Allocator,
    io: std.Io,
    map: *const std.process.Environ.Map,
) !settings_mod.Settings {
    const home = map.get("FRANKY_HOME") orelse map.get("HOME");
    const pwd = map.get("PWD");
    return settings_mod.loadLayered(allocator, io, pwd, home) catch
        try settings_mod.defaults(allocator);
}

/// Apply settings.json overlay fields onto bash_state.
pub fn applyBashSettingsOverlay(
    bash_state: *tools_mod.bash.SessionBashState,
    settings: *const settings_mod.Settings,
) void {
    if (settings.bash_timeout_ms) |ms| {
        bash_state.default_timeout_ms_override = ms;
    }
}

/// Apply settings.json overlay fields onto read_ctx.
pub fn applyReadSettingsOverlay(
    read_ctx: *tools_mod.read.ReadCtx,
    settings: *const settings_mod.Settings,
) void {
    if (settings.read_max_bytes) |b| {
        read_ctx.max_bytes_without_limit_override = b;
    }
}

/// Apply settings.json max_turns overlay onto cfg.
pub fn applyMaxTurnsSettingsOverlay(
    cfg: *cli_mod.Config,
    settings: *const settings_mod.Settings,
) void {
    if (cfg.max_turns != null) return; // CLI / profile already set it.
    if (settings.max_turns) |v| cfg.max_turns = v;
}

/// Apply settings.json retry policy overlay onto cfg.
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

/// v3.0 — apply `tools.compress.*` settings.json overlay onto `cfg`.
/// Settings fill in when CLI didn't set them (CLI always wins).
pub fn applyCompressionSettingsOverlay(
    cfg: *cli_mod.Config,
    settings: *const settings_mod.Settings,
) void {
    if (settings.compress_enabled) |v| cfg.compress = v;
    if (settings.compress_min_bytes) |v| cfg.compress_min_bytes = v;
    if (settings.compress_ccr) |v| cfg.compress_ccr = v;
    if (settings.compress_json) |v| cfg.compress_json = v;
    if (settings.compress_logs) |v| cfg.compress_logs = v;
    if (settings.compress_search) |v| cfg.compress_search = v;
    if (settings.compress_diff) |v| cfg.compress_diff = v;
    if (settings.compress_code) |v| cfg.compress_code = v;
    if (settings.compress_plain_text) |v| cfg.compress_plain_text = v;
}

/// v3.2 — apply `tools.memory.enabled` settings.json overlay onto `cfg`.
/// Settings fill in when CLI didn't set them (CLI always wins).
pub fn applyMemorySettingsOverlay(
    cfg: *cli_mod.Config,
    settings: *const settings_mod.Settings,
) void {
    if (settings.memory_enabled) |v| cfg.memory_enabled = v;
    if (settings.memory_nudge) |v| cfg.memory_nudge = v;
}

/// Apply permissions settings overlay onto permission store.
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

/// v3.x — apply `autoMode` settings overlay onto the permission store.
/// Builds the `AutoEnv` on the config arena and seeds the auto-mode
/// sets. The store borrows the `AutoEnv` pointer (arena-owned, session
/// lifetime) and the set entries (settings-owned, session lifetime).
///
/// Returns `true` when auto mode was enabled. The caller uses this
/// to decide whether to attach the permission gate even when
/// `--prompts` is off.
pub fn applyAutoModeSettingsOverlay(
    store: *permissions_mod.Store,
    settings: *const settings_mod.Settings,
    cfg: *const cli_mod.Config,
    arena_allocator: std.mem.Allocator,
    workspace_root: []const u8,
) !bool {
    // Auto mode is enabled when --auto is set OR the settings layer
    // has allow/deny entries. Environment-only settings (trusted
    // repos, domains) don't enable auto mode on their own — they're
    // only meaningful when the classifier is already on.
    const auto_on = cfg.auto or
        settings.auto_allow.len > 0 or
        settings.auto_soft_deny.len > 0 or
        settings.auto_hard_deny.len > 0;
    if (!auto_on) return false;

    // Build AutoEnv on the arena.
    const env = try arena_allocator.create(auto_mode_mod.AutoEnv);
    env.* = .{};
    env.trusted_repos = settings.auto_trusted_repos;
    env.source_control = settings.auto_source_control;
    env.trusted_domains = settings.auto_trusted_domains;
    // Removed: trusted_buckets, internal_package_registries, cicd_deploy_targets
    // — no classifier rule reads them.
    env.cloud_metadata_reachable = settings.auto_cloud_metadata_reachable orelse false;
    env.workspace_root = settings.auto_workspace_root orelse workspace_root;

    // Wire into store.
    store.auto_enabled = true;
    store.auto_env = env;

    // Seed auto-mode sets (borrowed entries from settings).
    for (settings.auto_allow) |entry| {
        try store.addAutoEntry(entry, .allow);
    }
    for (settings.auto_soft_deny) |entry| {
        try store.addAutoEntry(entry, .soft_deny);
    }
    for (settings.auto_hard_deny) |entry| {
        try store.addAutoEntry(entry, .hard_deny);
    }

    // CLI overlays (additive, lift-only). Parse CSV into arena-owned
    // slices and add to the sets.
    if (cfg.auto_allow_csv) |csv| {
        var it = std.mem.splitScalar(u8, csv, ',');
        while (it.next()) |entry| {
            const trimmed = std.mem.trim(u8, entry, " \t");
            if (trimmed.len == 0) continue;
            const owned = try arena_allocator.dupe(u8, trimmed);
            try store.addAutoEntry(owned, .allow);
        }
    }
    if (cfg.auto_deny_csv) |csv| {
        var it = std.mem.splitScalar(u8, csv, ',');
        while (it.next()) |entry| {
            const trimmed = std.mem.trim(u8, entry, " \t");
            if (trimmed.len == 0) continue;
            const owned = try arena_allocator.dupe(u8, trimmed);
            try store.addAutoEntry(owned, .hard_deny);
        }
    }

    return true;
}

/// Resolve prompts default from settings when CLI didn't set it.
pub fn resolvePromptsDefault(
    cfg: *const cli_mod.Config,
    settings: *const settings_mod.Settings,
) bool {
    if (cfg.prompts) return true; // CLI wins.
    return settings.prompts_default orelse false;
}

/// Resolve max_turns from CLI flag, env var, or null.
pub fn resolveMaxTurns(
    cfg: *const cli_mod.Config,
    map: *const std.process.Environ.Map,
) ?u32 {
    if (cfg.max_turns) |v| return v;
    if (parseEnvMapU32(map, "FRANKY_MAX_TURNS")) |v| return v;
    return null;
}

/// Resolve retry policy from CLI flags, settings, or defaults.
pub fn resolveRetryPolicy(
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

// ─── Provider resolution ────────────────────────────────────────

/// Resolved provider info (mirrors print.zig's ProviderInfo).
pub const ProviderInfo = struct {
    provider_name: []const u8,
    api_tag: []const u8,
    model_id: []const u8,
    api_key: ?[]const u8,
    auth_token: ?[]const u8,
    base_url: ?[]const u8,
    context_window: u32,
    max_output: u32,
    capabilities: ai.types.Capabilities,
};

/// Resolve provider from CLI config, env, auth.json, and settings.
/// This is the unified provider resolution used by all modes.
pub fn resolveProvider(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: *cli_mod.Config,
    map: *const std.process.Environ.Map,
) !ProviderInfo {
    const a = cfg.arena.allocator();

    var settings = try loadSettings(allocator, io, map);
    defer settings.deinit();
    applyThinkingOverride(cfg, &settings);

    var auth_state = try loadAuthState(a, allocator, io, map);
    defer if (auth_state) |*as| as.deinit();

    const models_extras = try loadModelsExtras(a, allocator, io, map);

    const creds = try resolveAllCredentials(a, cfg, map, auth_state);
    const chosen = chooseProvider(cfg, &creds, &settings);

    if (std.mem.eql(u8, chosen, "faux")) return buildFauxConfig(a, cfg, models_extras);
    if (std.mem.eql(u8, chosen, "anthropic")) return buildAnthropicConfig(a, cfg, &creds, &settings, models_extras);
    if (std.mem.eql(u8, chosen, "openai")) return buildOpenaiConfig(a, cfg, &creds, &settings, models_extras);
    if (std.mem.eql(u8, chosen, "gateway")) return buildGatewayConfig(a, cfg, map, &creds, auth_state, models_extras);
    if (std.mem.eql(u8, chosen, "google-gemini")) return buildGeminiConfig(a, cfg, &creds, models_extras);

    return error.UnknownProvider;
}

const ResolvedCredentials = struct {
    api_key: ?[]const u8 = null,
    auth_token: ?[]const u8 = null,
    openai_api_key: ?[]const u8 = null,
    gemini_api_key: ?[]const u8 = null,
    gemini_auth_token: ?[]const u8 = null,
    has_anthropic: bool = false,
    has_openai: bool = false,
    has_gemini: bool = false,
};

fn applyThinkingOverride(cfg: *cli_mod.Config, settings: *const settings_mod.Settings) void {
    if (!cfg.thinking_explicit) {
        if (ai.types.ThinkingLevel.fromString(settings.thinking)) |lvl| {
            cfg.thinking = lvl;
        }
    }
}

fn loadAuthState(a: std.mem.Allocator, allocator: std.mem.Allocator, io: std.Io, map: *const std.process.Environ.Map) !?auth_mod.Auth {
    const franky_home = map.get("FRANKY_HOME");
    const home = map.get("HOME");
    const auth_path = try authJsonPathFrom(a, franky_home, home);
    if (auth_path) |p| {
        return auth_mod.load(allocator, io, p) catch null;
    }
    return null;
}

fn loadModelsExtras(a: std.mem.Allocator, allocator: std.mem.Allocator, io: std.Io, map: *const std.process.Environ.Map) ![]const models_mod.Entry {
    const franky_home = map.get("FRANKY_HOME");
    const home = map.get("HOME");
    const models_path = try modelsJsonPathFrom(a, franky_home, home);
    if (models_path) |p| {
        const bytes = readWholeFileOpt(allocator, io, p) orelse return &.{};
        defer allocator.free(bytes);
        return models_mod.parseFromSlice(a, bytes) catch &.{};
    }
    return &.{};
}

fn resolveAllCredentials(a: std.mem.Allocator, cfg: *const cli_mod.Config, map: *const std.process.Environ.Map, auth_state: ?auth_mod.Auth) !ResolvedCredentials {
    const anthropic_file = if (auth_state) |as| as.get("anthropic") else null;
    const openai_file = if (auth_state) |as| as.get("openai") else null;
    const gemini_file = if (auth_state) |as| as.get("google-gemini") else null;

    const api_key: ?[]const u8 = blk: {
        if (cfg.api_key) |k| break :blk k;
        if (map.get("ANTHROPIC_API_KEY")) |k| break :blk try a.dupe(u8, k);
        if (anthropic_file) |rec| if (rec.api_key) |k| break :blk try a.dupe(u8, k);
        break :blk null;
    };
    const auth_token: ?[]const u8 = blk: {
        if (cfg.auth_token) |t| break :blk t;
        if (map.get("ANTHROPIC_AUTH_TOKEN")) |t| break :blk try a.dupe(u8, t);
        if (map.get("CLAUDE_CODE_OAUTH_TOKEN")) |t| break :blk try a.dupe(u8, t);
        if (anthropic_file) |rec| if (rec.access_token) |t| break :blk try a.dupe(u8, t);
        break :blk null;
    };
    const openai_api_key: ?[]const u8 = blk: {
        if (map.get("OPENAI_API_KEY")) |k| break :blk try a.dupe(u8, k);
        if (openai_file) |rec| if (rec.api_key) |k| break :blk try a.dupe(u8, k);
        break :blk null;
    };
    const gemini_api_key: ?[]const u8 = blk: {
        if (map.get("GEMINI_API_KEY")) |k| break :blk try a.dupe(u8, k);
        if (map.get("GOOGLE_API_KEY")) |k| break :blk try a.dupe(u8, k);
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

fn chooseProvider(cfg: *const cli_mod.Config, creds: *const ResolvedCredentials, settings: *const settings_mod.Settings) []const u8 {
    if (cfg.offline) return "faux";
    if (cfg.provider) |p| return p;
    if (creds.has_anthropic) return "anthropic";
    if (creds.has_openai) return "openai";
    if (creds.has_gemini) return "google-gemini";
    if (std.mem.eql(u8, settings.default_provider, "faux")) return "faux";
    return "faux";
}

fn buildFauxConfig(a: std.mem.Allocator, cfg: *const cli_mod.Config, models_extras: []const models_mod.Entry) ProviderInfo {
    const model = cfg.model orelse "faux-1";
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

fn buildAnthropicConfig(a: std.mem.Allocator, cfg: *const cli_mod.Config, creds: *const ResolvedCredentials, settings: *const settings_mod.Settings, models_extras: []const models_mod.Entry) !ProviderInfo {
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

fn buildOpenaiConfig(a: std.mem.Allocator, cfg: *const cli_mod.Config, creds: *const ResolvedCredentials, settings: *const settings_mod.Settings, models_extras: []const models_mod.Entry) !ProviderInfo {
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

fn buildGatewayConfig(a: std.mem.Allocator, cfg: *const cli_mod.Config, map: *const std.process.Environ.Map, creds: *const ResolvedCredentials, auth_state: ?auth_mod.Auth, models_extras: []const models_mod.Entry) !ProviderInfo {
    const gateway_file = if (auth_state) |as| as.get("gateway") else null;
    const base_url_str: ?[]const u8 = cfg.base_url orelse blk: {
        if (map.get("FRANKY_GATEWAY_URL")) |u| break :blk try a.dupe(u8, u);
        if (map.get("OPENAI_BASE_URL")) |u| break :blk try a.dupe(u8, u);
        break :blk null;
    };
    const effective_key: ?[]const u8 = cfg.api_key orelse creds.openai_api_key orelse blk: {
        if (map.get("FRANKY_GATEWAY_TOKEN")) |t| break :blk try a.dupe(u8, t);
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

fn buildGeminiConfig(a: std.mem.Allocator, cfg: *const cli_mod.Config, creds: *const ResolvedCredentials, models_extras: []const models_mod.Entry) !ProviderInfo {
    const model = cfg.model orelse try a.dupe(u8, "gemini-2.0-flash");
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

fn finalize(
    arena_alloc: std.mem.Allocator,
    info_in: ProviderInfo,
    cfg: *const cli_mod.Config,
    extras: []const models_mod.Entry,
) ProviderInfo {
    _ = arena_alloc;
    var info = info_in;
    if (models_mod.lookup(extras, info.model_id)) |entry| {
        info.context_window = entry.context_window;
        info.max_output = entry.max_output;
        info.capabilities = .{
            .vision = entry.capabilities.vision,
            .tool_use = entry.capabilities.tool_use,
            .reasoning = if (cfg.thinking != .off) true else entry.capabilities.reasoning,
            .cache = entry.capabilities.cache,
            .streaming = entry.capabilities.streaming,
        };
    } else {
        info.capabilities = .{
            .tool_use = true,
            .reasoning = cfg.thinking != .off,
        };
    }
    // v3.x — apply profile-level vision override. Wins over both the
    // catalog default and the else-branch default.
    if (cfg.vision_override) |v| info.capabilities.vision = v;
    return info;
}

/// Resolve Anthropic model aliases (e.g. "sonnet" → "claude-sonnet-4-6").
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

// ─── Path helpers ───────────────────────────────────────────────

/// v3.2 — Open the SQLite memory store. Returns null (degraded mode)
/// when allocation or store init fails, after logging a warning. The
/// caller owns the returned `MemoryState` (allocated on `arena_alloc`).
fn initMemoryState(
    arena_alloc: std.mem.Allocator,
    allocator: std.mem.Allocator,
    io: std.Io,
    db_path: []const u8,
    data_dir: []const u8,
) ?*memory_mod.MemoryState {
    const mem = arena_alloc.create(memory_mod.MemoryState) catch |err| {
        ai.log.log(.warn, "memory", "alloc_failed", "err={s} — memory disabled", .{@errorName(err)});
        return null;
    };
    mem.* = memory_mod.MemoryState.init(allocator, io, .{
        .db_path = db_path,
        .data_dir = data_dir,
    }) catch |err| {
        ai.log.log(.warn, "memory", "store_init_failed", "path={s} err={s} — memory disabled (degraded mode)", .{ db_path, @errorName(err) });
        arena_alloc.destroy(mem);
        return null;
    };
    // v3.2 — re-point ctx.store at the now-stable `mem` address.
    // `init()` captured a pointer to its local `store`, which dangles
    // after the by-value return into `mem.*`.
    mem.repointCtx();
    return mem;
}

/// v3.2 — Bundle returned by `initMemoryFromEnv`. Both pointers are
/// allocated on `arena_alloc` and owned by the caller (deinit via
/// `MemoryState.deinit` + `arena_alloc.destroy`). Either may be null:
/// `state` is null when memory is disabled or the store failed to open
/// (degraded mode); `guardrail` is additionally null when `memory_nudge`
/// is off or `state` is null.
pub const MemoryInit = struct {
    state: ?*memory_mod.MemoryState = null,
    guardrail: ?*memory_guard_mod.MemoryGuardrail = null,
};

/// v3.2 — Resolve the memory db + data-dir paths from the environment
/// (mirroring `resolve()`'s Step 12.5), open the SQLite store, and
/// optionally build the nudge guardrail. Returns a bundle with `state`
/// null in degraded mode (alloc failure or store init failure), after
/// logging a warning. The nudge guardrail is only built when both
/// `cfg.memory_nudge` is true and the store opened successfully.
///
/// Both pointers are allocated on `arena_alloc`; the caller owns them.
/// This is the shared entry point used by `resolve()` (print mode) and
/// the proxy/rpc mode drivers so all three modes wire memory identically.
pub fn initMemoryFromEnv(
    arena_alloc: std.mem.Allocator,
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: *cli_mod.Config,
    environ_map: *std.process.Environ.Map,
) !MemoryInit {
    if (!cfg.memory_enabled) return .{};

    const franky_home = environ_map.get("FRANKY_HOME") orelse blk: {
        if (environ_map.get("HOME")) |h| break :blk h;
        break :blk null;
    };
    const db_path = if (franky_home) |h|
        try std.fs.path.join(arena_alloc, &.{ h, "memory.db" })
    else
        try arena_alloc.dupe(u8, "./memory.db");
    const data_dir = if (franky_home) |h|
        try std.fs.path.join(arena_alloc, &.{ h, "memory" })
    else
        try arena_alloc.dupe(u8, "./memory");
    // Ensure the data dir exists for the memory store.
    std.Io.Dir.cwd().createDirPath(io, data_dir) catch {};

    var out: MemoryInit = .{};
    out.state = initMemoryState(arena_alloc, allocator, io, db_path, data_dir);
    // v3.2 — degraded mode: store failed to open. Flip the config flag
    // off so buildSystemPromptIo suppresses the Memory Tools hint
    // (otherwise the LLM would see the hint but have no tools). Doing it
    // here means all three mode drivers get it for free.
    if (out.state == null) {
        cfg.memory_enabled = false;
        return out;
    }
    if (cfg.memory_nudge) {
        const mg = try arena_alloc.create(memory_guard_mod.MemoryGuardrail);
        mg.* = memory_guard_mod.MemoryGuardrail.init(.{ .enabled = true });
        out.guardrail = mg;
    }
    return out;
}

fn authJsonPathFrom(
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

fn modelsJsonPathFrom(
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

fn readWholeFileOpt(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ?[]u8 {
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

// ─── Pre-rendered review config block ─────────────────────────────
fn buildReviewConfigBlock(
    allocator: std.mem.Allocator,
    settings: *const settings_mod.Settings,
) !?[]u8 {
    if (settings.review_profiles.len == 0) return null;
    const ca = allocator;
    var pb: std.ArrayList(u8) = .empty;
    defer pb.deinit(ca);
    for (settings.review_profiles, 0..) |p, i| {
        if (i > 0) try pb.appendSlice(ca, ", ");
        try pb.appendSlice(ca, p);
    }
    const profiles_csv = try pb.toOwnedSlice(ca);
    defer ca.free(profiles_csv);
    return try std.fmt.allocPrint(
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

// ─── Shared tool-building helpers ─────────────────────────────────
//
// Extracted from `resolve()` so that print, rpc, and proxy modes can all
// build the same base tool set + final tool list without duplicating the
// ~50-line pipeline. `resolve()` itself calls these internally.

/// Inputs for the base (always-present) tool set. When `workspace` is
/// non-null, the path-taking tools get workspace-scoped variants; otherwise
/// they get the plain (no-safety-check) variants. `bash_ctx` and
/// `web_search_ctx` carry session-owned state when available.
pub const BaseToolInputs = struct {
    workspace: ?*const tools_mod.workspace.Workspace = null,
    bash_ctx: ?*tools_mod.bash.BashCtx = null,
    bash_state: ?*tools_mod.bash.SessionBashState = null,
    read_ctx: ?*const tools_mod.read.ReadCtx = null,
    web_search_ctx: ?*const tools_mod.web_search.WebSearchCtx = null,
};

/// Build the 9 base tools (read/write/edit/bash/ls/find/grep/web_search/
/// web_fetch) with workspace-or-plain variants, then filter by `role`.
/// Returns a caller-owned slice allocated on `allocator`.
///
/// `resolve()` calls this internally; rpc/proxy can call it directly when
/// they need session-owned ctx pointers (build with null ctx first, then
/// patch the tool.ctx field after the session struct is initialized).
/// v3.x — pre-filter MCP tools for auto mode. Removes any MCP tool
/// (`mcp__<server>__<tool>`) that the classifier would block AND
/// that isn't in `autoMode.allow` (exact or wildcard). Also removes
/// tools in `autoMode.hardDeny` / `autoMode.softDeny` (without an
/// `allow` override). This prevents the model from seeing destructive
/// MCP tools, saving a wasted turn on an inevitable denial.
///
/// Tools in `permissions.ask` are KEPT — the user needs to see them
/// to be prompted. Non-MCP tools pass through unchanged. When auto
/// mode is off, the caller skips this function entirely.
pub fn filterMcpToolsForAutoMode(
    allocator: std.mem.Allocator,
    all: []const at.AgentTool,
    store: *const permissions_mod.Store,
) ![]at.AgentTool {
    var out: std.ArrayList(at.AgentTool) = .empty;
    errdefer out.deinit(allocator);
    for (all) |t| {
        if (!std.mem.startsWith(u8, t.name, "mcp__")) {
            try out.append(allocator, t);
            continue;
        }
        // Check --allow-tools CLI flag and autoMode.allow (exact +
        // wildcard) first — overrides soft_deny and the classifier,
        // but NOT hard_deny.
        if (permissions_mod.Store.autoSetMatches(&store.auto_allow, t.name, "{}") or
            permissions_mod.Store.autoSetMatches(&store.allow_tools, t.name, "{}"))
        {
            try out.append(allocator, t);
            continue;
        }
        // Check autoMode.hardDeny and --deny-tools CLI flag — always
        // blocked, no override.
        if (permissions_mod.Store.autoSetMatches(&store.auto_hard_deny, t.name, "{}") or
            permissions_mod.Store.autoSetMatches(&store.deny_tools, t.name, "{}"))
        {
            continue; // skip — hard denied
        }
        // Check autoMode.softDeny — blocked unless allow matched.
        if (permissions_mod.Store.autoSetMatches(&store.auto_soft_deny, t.name, "{}")) {
            continue; // skip — soft denied
        }
        // Check the safe allow-list.
        if (auto_mode_mod.mcpToolWouldPass(t.name)) {
            try out.append(allocator, t);
            continue;
        }
        // Tool would be blocked by the classifier — skip it.
    }
    return out.toOwnedSlice(allocator);
}

pub fn buildBaseToolSet(
    allocator: std.mem.Allocator,
    role: role_mod.Role,
    inputs: BaseToolInputs,
) ![]at.AgentTool {
    var all_tools: [9]at.AgentTool = undefined;
    {
        var i: usize = 0;
        if (inputs.workspace) |ws| {
            all_tools[i] = if (inputs.read_ctx) |rc| tools_mod.read.toolWithCtx(rc) else tools_mod.read.tool();
            i += 1;
            all_tools[i] = tools_mod.write.toolWithWorkspace(ws);
            i += 1;
            all_tools[i] = tools_mod.edit.toolWithWorkspace(ws);
            i += 1;
            all_tools[i] = if (inputs.bash_ctx) |bc| tools_mod.bash.toolWithStateAndWorkspace(bc) else if (inputs.bash_state) |bs| tools_mod.bash.toolWithState(bs) else tools_mod.bash.tool();
            i += 1;
            all_tools[i] = tools_mod.ls.toolWithWorkspace(ws);
            i += 1;
            all_tools[i] = tools_mod.find.toolWithWorkspace(ws);
            i += 1;
            all_tools[i] = tools_mod.grep.toolWithWorkspace(ws);
            i += 1;
        } else {
            all_tools[i] = if (inputs.read_ctx) |rc| tools_mod.read.toolWithCtx(rc) else tools_mod.read.tool();
            i += 1;
            all_tools[i] = tools_mod.write.tool();
            i += 1;
            all_tools[i] = tools_mod.edit.tool();
            i += 1;
            all_tools[i] = if (inputs.bash_state) |bs| tools_mod.bash.toolWithState(bs) else tools_mod.bash.tool();
            i += 1;
            all_tools[i] = tools_mod.ls.tool();
            i += 1;
            all_tools[i] = tools_mod.find.tool();
            i += 1;
            all_tools[i] = tools_mod.grep.tool();
            i += 1;
        }
        if (inputs.web_search_ctx) |wsc| {
            all_tools[i] = tools_mod.web_search.toolWithCtx(wsc);
            i += 1;
            all_tools[i] = tools_mod.web_fetch.toolWithCtx(wsc);
            i += 1;
        } else {
            all_tools[i] = tools_mod.web_search.tool();
            i += 1;
            all_tools[i] = tools_mod.web_fetch.tool();
            i += 1;
        }
    }
    const role_gate = role_mod.RoleGate.init(role);
    return try role_mod.filterTools(allocator, &all_tools, role_gate.set);
}

/// Inputs for `finalizeToolSet` — the mode-specific late-binding pieces
/// that can't be built by `buildBaseToolSet` because they need the
/// session struct (subagent ctx, guardrail state, ccr ctx, memory state).
pub const ToolBindingCtx = struct {
    /// Role-filtered base tools (from `buildBaseToolSet`).
    base_tools: []const at.AgentTool,
    /// Extension-contributed tools (may be empty).
    ext_tools: []const at.AgentTool = &.{},
    subagent_ctx: *const tools_mod.subagent.Ctx,
    preset_registry: *const tools_mod.subagent.PresetRegistry,
    guardrail_state: *agent.guardrails.GuardrailState,
    /// CCR context pointer for `ccr_retrieve`. Pass `null` to insert the
    /// tool with a placeholder ctx that the mode driver patches after
    /// session init (same pattern as `resolve()` at line 1259).
    ccr_ctx: ?*compression_mod.CcrContext = null,
    /// When non-null, appends `memory_search` + `memory_save` +
    /// `memory_delete` + `memory_list`.
    memory_state: ?*memory_mod.MemoryState = null,
};

/// Assemble the final tool list: base + extensions + the built-in extras
/// (subagent, listPresets, finishTask, ccr_retrieve) and optionally
/// memory tools. Returns a caller-owned slice allocated on `allocator`.
///
/// `resolve()` calls this internally; rpc/proxy can call it directly to
/// avoid duplicating the append logic.
pub fn finalizeToolSet(
    allocator: std.mem.Allocator,
    ctx: ToolBindingCtx,
) ![]at.AgentTool {
    const base_len = ctx.base_tools.len + ctx.ext_tools.len;
    const extra: usize = if (ctx.memory_state != null) 8 else 4;
    const slice = try allocator.alloc(at.AgentTool, base_len + extra);
    @memcpy(slice[0..ctx.base_tools.len], ctx.base_tools);
    if (ctx.ext_tools.len > 0) {
        @memcpy(slice[ctx.base_tools.len..][0..ctx.ext_tools.len], ctx.ext_tools);
    }
    slice[base_len] = tools_mod.subagent.toolWithCtx(ctx.subagent_ctx);
    slice[base_len + 1] = tools_mod.subagent.listPresetsToolWithCtx(ctx.preset_registry);
    slice[base_len + 2] = ctx.guardrail_state.finishTaskTool();
    slice[base_len + 3] = tools_mod.ccr_retrieve.toolWithCtxAndStats(ctx.ccr_ctx);
    if (ctx.memory_state) |ms| {
        slice[base_len + 4] = tools_mod.memory_search.tool(ms);
        slice[base_len + 5] = tools_mod.memory_save.tool(ms);
        slice[base_len + 6] = tools_mod.memory_delete.tool(ms);
        slice[base_len + 7] = tools_mod.memory_list.tool(ms);
    }
    return slice;
}

// ─── Main resolve entry point ───────────────────────────────────

/// Resolve a complete configuration from CLI args, env, and settings.
///
/// This is the single entry point all four modes call. It:
/// 1. Applies env-var overrides to cfg fields still at default.
/// 2. Loads and applies settings.json layers.
/// 3. Resolves the provider (credentials, model, auth).
/// 4. Sets up the provider registry.
/// 5. Builds workspace, bash state, read ctx.
/// 6. Filters tools by role + tools_filter.
/// 7. Sets up permission store.
/// 8. Builds preset registry and loads extensions.
/// 9. Loads skills.
/// 10. Initializes guardrail state.
/// 11. Builds subagent context.
/// 12. Renders review config block.
///
/// Everything allocated is owned by the returned `ResolvedConfig.arena`
/// (or by the cfg arena, which outlives the config).
pub fn resolve(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: *cli_mod.Config,
    environ: std.process.Environ,
    environ_map: *std.process.Environ.Map,
    argv: []const []const u8,
) !ResolvedConfig {
    _ = argv; // needed only for proxy mode restart
    var arena = std.heap.ArenaAllocator.init(allocator);
    const a = arena.allocator();
    errdefer arena.deinit();

    // ── Step 1: Apply env-var overrides ──────────────────────────
    applyEnvOverrides(cfg, environ_map);
    try validateToolSearchOptions(cfg);

    // ── Step 2: Load settings + apply profile overlays ───────────
    var settings = try loadSettings(allocator, io, environ_map);
    defer settings.deinit();

    // ── Step 3: Resolve log level (caller uses this to init logger) ─
    const log_level = resolveLogLevel(cfg, environ_map);
    const log_file = resolveLogFile(cfg, environ_map);
    const http_trace_dir = resolveHttpTraceDir(cfg, environ_map);
    const log_per_session = resolveLogPerSession(cfg, environ_map);

    // ── Step 4: Apply settings overlays to cfg ──────────────────
    applyMaxTurnsSettingsOverlay(cfg, &settings);
    applyRetrySettingsOverlay(cfg, &settings);
    applyCompressionSettingsOverlay(cfg, &settings);
    applyMemorySettingsOverlay(cfg, &settings);

    // ── Step 5: Resolve provider ──────────────────────────────────
    const provider = try resolveProvider(allocator, io, cfg, environ_map);

    // ── Step 6: Register providers ────────────────────────────────
    var reg = ai.registry.Registry.init(allocator);
    errdefer reg.deinit();

    // Faux provider — arena-allocated so the registry's userdata pointer
    // remains valid after resolve() returns.
    const faux_ptr = try a.create(ai.providers.faux.FauxProvider);
    errdefer a.destroy(faux_ptr);
    faux_ptr.* = ai.providers.faux.FauxProvider.init(allocator);
    errdefer faux_ptr.deinit();
    try reg.register(.{
        .api = "faux",
        .provider = "faux",
        .stream_fn = fauxShim,
        .userdata = @ptrCast(faux_ptr),
    });
    try reg.register(.{
        .api = "anthropic-messages",
        .provider = "anthropic",
        .stream_fn = ai.providers.anthropic.streamFn,
    });
    try reg.register(.{
        .api = "openai-chat-completions",
        .provider = "openai",
        .stream_fn = ai.providers.openai_chat.streamFn,
    });
    try reg.register(.{
        .api = "openai-compatible-gateway",
        .provider = "gateway",
        .stream_fn = ai.providers.openai_gateway.streamFn,
    });
    try reg.register(.{
        .api = "google-gemini",
        .provider = "google-gemini",
        .stream_fn = ai.providers.google_gemini.streamFn,
    });

    // Faux provider seeding — use arena allocation so data survives resolve() return.
    if (std.mem.eql(u8, provider.provider_name, "faux")) {
        // Explicit scripts are a test surface for print-mode output contracts.
        // Without them the historical prompt echo is byte-for-byte unchanged.
        if (environ_map.get("FRANKY_FAUX_ERROR")) |message| {
            const faux_events = try a.alloc(ai.providers.faux.Event, 1);
            faux_events[0] = .{ .err = .{ .code = .internal, .message = message } };
            try faux_ptr.push(.{ .events = faux_events[0..] });
        } else if (environ_map.get("FRANKY_FAUX_TOOL_LOOP") != null) {
            const faux_events = try a.alloc(ai.providers.faux.Event, 1);
            faux_events[0] = .{ .tool_call = .{ .id = "faux-loop", .name = "unknown-tool", .args_json = "{}" } };
            try faux_ptr.push(.{ .events = faux_events[0..] });
        } else {
            const faux_reply = environ_map.get("FRANKY_FAUX_RESPONSE") orelse try std.fmt.allocPrint(a, "you said: {s}", .{cfg.prompt});
            const faux_events = try a.alloc(ai.providers.faux.Event, 2);
            faux_events[0] = .{ .text = .{ .text = faux_reply, .chunk_size = 8 } };
            faux_events[1] = .{ .usage = .{
                .input = 20,
                .output = 7,
                .cache_read = 3,
                .cache_write = 2,
                .cost_output = 0.0105,
            } };
            try faux_ptr.push(.{ .events = faux_events[0..] });
        }
    }

    // ── Step 7: Workspace + env policy ───────────────────────────
    const workspace_root: ?[]const u8 = environ.getPosix("PWD");
    const workspace_state: ?*tools_mod.workspace.Workspace = if (workspace_root) |root| blk: {
        const ws = try a.create(tools_mod.workspace.Workspace);
        errdefer a.destroy(ws);
        ws.* = .{ .root = root, .host_env = environ_map };
        break :blk ws;
    } else null;

    const bash_state = try a.create(tools_mod.bash.SessionBashState);
    errdefer a.destroy(bash_state);
    bash_state.* = tools_mod.bash.SessionBashState.init(allocator);
    errdefer bash_state.deinit();
    const read_ctx = try a.create(tools_mod.read.ReadCtx);
    errdefer a.destroy(read_ctx);
    read_ctx.* = .{
        .workspace = workspace_state,
    };

    // Apply settings overlays to bash/read state
    applyBashSettingsOverlay(bash_state, &settings);
    applyReadSettingsOverlay(read_ctx, &settings);

    // ── Step 8: Build tool set ───────────────────────────────────
    const bash_ctx = try a.create(tools_mod.bash.BashCtx);
    errdefer a.destroy(bash_ctx);
    bash_ctx.* = .{
        .state = bash_state,
        .workspace = workspace_state,
    };
    const web_search_ctx = try a.create(tools_mod.web_search.WebSearchCtx);
    errdefer a.destroy(web_search_ctx);
    web_search_ctx.* = .{
        .environ_map = environ_map,
    };

    var startup_warnings: std.ArrayList([]const u8) = .empty;

    const active_role = if (cfg.role) |s|
        try role_mod.Role.fromString(s)
    else
        role_mod.Role.plan;
    const role_gate = try a.create(role_mod.RoleGate);
    errdefer a.destroy(role_gate);
    role_gate.* = role_mod.RoleGate.init(active_role);

    // ── Step 8: Build base tool set (role-filtered) ─────────────
    const role_filtered_tools = try buildBaseToolSet(allocator, active_role, .{
        .workspace = workspace_state,
        .bash_ctx = bash_ctx,
        .bash_state = bash_state,
        .read_ctx = read_ctx,
        .web_search_ctx = web_search_ctx,
    });
    defer allocator.free(role_filtered_tools);

    // ── Step 9: Permission store ─────────────────────────────────
    const permission_store = try a.create(permissions_mod.Store);
    errdefer a.destroy(permission_store);
    permission_store.* = permissions_mod.Store.init(allocator);
    errdefer permission_store.deinit();
    try applyPermissionsSettingsOverlay(permission_store, &settings);
    const prompts_enabled = resolvePromptsDefault(cfg, &settings);
    if (cfg.yes) permission_store.yes_to_all = true;
    if (cfg.allow_tools_csv) |s| try permission_store.addAllowList(s);
    if (cfg.deny_tools_csv) |s| try permission_store.addDenyList(s);
    if (cfg.ask_tools_csv) |s| try permission_store.addAskList(s);

    // v3.x — auto-mode overlay. Enables the classifier even when
    // --prompts is off. The gate is attached below when either
    // prompts or auto mode is active.
    const ws_root: []const u8 = if (workspace_state) |ws| ws.root else "";
    const auto_enabled = try applyAutoModeSettingsOverlay(
        permission_store,
        &settings,
        cfg,
        a,
        ws_root,
    );

    try permissions_mod.maybeAttachPersistence(
        permission_store,
        cfg.remember_permissions,
        cfg.arena.allocator(),
        io,
        environ_map,
    );
    const session_gates = try a.create(permissions_mod.SessionGates);
    errdefer a.destroy(session_gates);
    session_gates.* = .{
        .role = role_gate,
        .permissions = if (prompts_enabled or auto_enabled) permission_store else null,
    };

    // ── Step 10: Preset registry + extensions ────────────────────
    const preset_registry = try a.create(tools_mod.subagent.PresetRegistry);
    // The wrapper struct lives on the resolver arena (stable address
    // for `Ctx.presets`), but the map's internal allocation uses the
    // PARENT allocator so `PresetRegistry.deinit` frees it correctly
    // in `ResolvedConfig.deinit` — the arena's `free` is a no-op for
    // non-tail allocations and would leak the map backing store.
    preset_registry.* = tools_mod.subagent.PresetRegistry.init(allocator);
    try tools_mod.subagent.registerBuiltinPresets(preset_registry);

    var ext_manager = extensions_mod.Manager.init(allocator);
    ext_manager.presets = preset_registry;
    errdefer ext_manager.deinit();
    try ext_manager.loadFromConfig(io, cfg.extensions, ext_catalog.lookup);

    // ── Step 11: Build final tool list (role-filtered + extensions + built-in tools) ─
    const ext_tools = ext_manager.tools();
    const final_tools = blk: {
        const slice = try a.alloc(at.AgentTool, role_filtered_tools.len + ext_tools.len + 3);
        @memcpy(slice[0..role_filtered_tools.len], role_filtered_tools);
        if (ext_tools.len > 0) {
            @memcpy(slice[role_filtered_tools.len..][0..ext_tools.len], ext_tools);
        }
        // Add subagent, listPresets, and finishTask tools later
        // (they need subagent_ctx and guardrail_state which are built below).
        break :blk slice;
    };

    // ── Step 12: Guardrail state ─────────────────────────────────
    const guardrail_state = try a.create(agent.guardrails.GuardrailState);
    errdefer a.destroy(guardrail_state);
    guardrail_state.* = try agent.guardrails.GuardrailState.init(
        allocator,
        .{ .workspace_dir = workspace_root orelse "." },
        io,
    );
    errdefer guardrail_state.deinit();

    // ── Step 12.5: Memory state + guardrail (v3.2) ──────────────
    // Open the SQLite store under $FRANKY_HOME/memory.db (or
    // $HOME/.franky/memory.db). When memory is disabled or the store
    // fails to open, we run in degraded mode: memory_state stays
    // null, the memory tools are not registered, and the system
    // prompt hint is omitted. Everything else works normally.
    var memory_state: ?*memory_mod.MemoryState = null;
    var memory_guardrail: ?*memory_guard_mod.MemoryGuardrail = null;
    {
        const mem = try initMemoryFromEnv(a, allocator, io, cfg, environ_map);
        memory_state = mem.state;
        memory_guardrail = mem.guardrail;
        if (memory_guardrail) |mg| {
            // Wire the guardrail into the GuardrailState so the loop's
            // afterToolCall + betweenTurns forward to it.
            guardrail_state.memory_guardrail = mg;
        }
    }
    // Common errdefer cleanup (no-op when null).
    errdefer if (memory_state) |ms| ms.deinit();
    errdefer if (memory_guardrail) |mg| a.destroy(mg);

    // ── Step 13: Subagent context ────────────────────────────────
    // Build the Ctx first, then wire in the tools that reference it.
    // `parent_session_dir` is late-bound by the mode after session init.
    const subagent_params_json = try tools_mod.subagent.buildParametersJson(a, preset_registry);

    const subagent_ctx = try a.create(tools_mod.subagent.Ctx);
    errdefer a.destroy(subagent_ctx);
    subagent_ctx.* = .{
        .registry = &reg,
        .environ = environ,
        .environ_map = environ_map,
        .parent_tools = final_tools,
        .parent_role = active_role,
        .parent_profile = cfg.profile orelse "",
        .presets = preset_registry,
        .parameters_json_owned = subagent_params_json,
        .permission_store = if (prompts_enabled) permission_store else null,
        .permission_prompter_slot = null,
        .parent_session_dir = null,
        // v1.31.0 — wire the workspace so `context_file` paths get
        // canonicalized with the same path-safety as the `read` tool.
        .workspace = workspace_state,
    };
    const all_final_tools = try finalizeToolSet(a, .{
        .base_tools = role_filtered_tools,
        .ext_tools = ext_tools,
        .subagent_ctx = subagent_ctx,
        .preset_registry = preset_registry,
        .guardrail_state = guardrail_state,
        .ccr_ctx = null, // patched by the mode driver after session creation
        .memory_state = memory_state,
    });

    // ── Step 13.5: MCP client tool discovery (v0.30.0) ────────
    // When --mcp-configs is set, parse the config files, connect to
    // each external MCP server, discover their tools, and append
    // them to the tool set. Tools are namespaced as `server__tool`.
    var mcp_client_ptr: ?*mcp_mod.McpClient = null;
    const final_with_mcp = try discoverMcpTools(a, io, cfg, environ_map, all_final_tools, &mcp_client_ptr, .{ .authorize = .{
        .on_authorization_url = mcpOAuthStderrSink,
        // The consent sink only receives `userdata` + strings, so the
        // `io` handle is handed over through the userdata slot. It is
        // arena-allocated (mirrors `faux_ptr` / `preset_registry`
        // above) rather than `&io_mut` from this frame: the sink
        // contract promises one call per consent attempt but not that
        // the call is synchronous with `resolve()`, so a pointer to a
        // `resolve()` stack local is a latent dangling pointer. See
        // `mcpOAuthIoSlot`.
        .userdata = try mcpOAuthIoSlot(a, io),
        .interactive = true,
    } });

    // v3.x — auto-mode MCP pre-filter: remove MCP tools that the
    // classifier would block (not in the safe allow-list) AND that
    // aren't in autoMode.allow. This prevents the model from even
    // seeing destructive MCP tools like `delete_ticket`, saving a
    // wasted turn + tokens on an inevitable denial.
    const auto_filtered = if (permission_store.auto_enabled)
        try filterMcpToolsForAutoMode(a, final_with_mcp, permission_store)
    else
        final_with_mcp;

    // ── Step 13.6: MCP code mode (--mcp-code-mode) ───────────────
    // Instead of exposing each `mcp__*` schema to the model, generate the
    // Python SDK, start the UDS bridge, and swap the raw MCP tools for a
    // single sandboxed `code_exec` tool. Only engages when code mode is on,
    // the role permits code_exec, and at least one MCP tool was discovered.
    var mcp_bridge_ptr: ?*mcp_bridge_mod.McpBridge = null;
    var mcp_code_exec_ctx_ptr: ?*tools_mod.code_exec.CodeExecCtx = null;
    const final_filtered = try setupMcpCodeMode(
        a,
        allocator,
        io,
        cfg,
        role_gate.set,
        workspace_root,
        if (prompts_enabled) permission_store else null,
        auto_filtered,
        &mcp_bridge_ptr,
        &mcp_code_exec_ctx_ptr,
    );

    // Update subagent ctx's parent_tools to include MCP tools.
    subagent_ctx.parent_tools = final_filtered;

    // ── Step 14: Build review config block ───────────────────────
    const review_block = try buildReviewConfigBlock(a, &settings);

    // ── Step 15: Resolve retry policy ─────────────────────────────
    const retry_policy = resolveRetryPolicy(cfg, &settings);

    // ── Step 16: Resolve max_turns ────────────────────────────────
    const max_turns_val = resolveMaxTurns(cfg, environ_map) orelse @as(u32, 100);

    // ── Step 17: Build skills state (lightweight — no rendering) ─
    // Skills rendering happens in buildSystemPrompt which is called
    // separately by the mode. Here we just note that skills are loaded.
    const skills_state = SkillsState{
        .owned = false,
        .skills = .empty,
        .active = .empty,
    };

    // ── OpenRouter app-attribution headers ──────────────────────
    // Computed once on the config arena; null when the resolved
    // `base_url` is not an OpenRouter endpoint. Overrides come from
    // profile/env-resolved `cfg` fields; anything left null falls back
    // to the built-in franky identity. See `ai/openrouter_attribution.zig`.
    const attribution_headers = ai.openrouter_attribution.attributionHeaders(
        a,
        provider.base_url,
        .{
            .referer = cfg.http_referer,
            .title = cfg.openrouter_title,
            .categories = cfg.openrouter_categories,
        },
    ) catch null;

    const search = try setupToolSearch(a, allocator, io, cfg, final_filtered, permission_store);
    errdefer if (search.active) |active| active.deinit();

    return ResolvedConfig{
        .provider_name = provider.provider_name,
        .model_id = provider.model_id,
        .api_key = provider.api_key,
        .auth_token = provider.auth_token,
        .api_tag = provider.api_tag,
        .base_url = provider.base_url,
        .thinking_level = cfg.thinking,
        .context_window = provider.context_window,
        .max_output = provider.max_output,
        .capabilities = provider.capabilities,
        .connect_timeout_ms = resolveTimeouts(cfg, environ_map).connect_ms,
        .upload_timeout_ms = resolveTimeouts(cfg, environ_map).upload_ms,
        .first_byte_timeout_ms = resolveTimeouts(cfg, environ_map).first_byte_ms,
        .event_gap_timeout_ms = resolveTimeouts(cfg, environ_map).event_gap_ms,
        .text_tool_call_fallback = cfg.text_tool_call_fallback,
        .max_full_tool_results = settings.max_full_tool_results orelse 0,
        .registry = reg,
        .faux_provider = faux_ptr,
        .active_tool_set = search.active,
        .tools = search.tools,
        .permission_store = permission_store,
        .session_gates = session_gates,
        .preset_registry = preset_registry,
        .ext_manager = ext_manager,
        .skills = skills_state,
        .guardrail_state = guardrail_state,
        .bash_default_timeout_ms = settings.bash_timeout_ms,
        .read_max_bytes_without_limit = settings.read_max_bytes,
        .retry_policy = retry_policy,
        .max_turns = max_turns_val,
        .prompts_enabled = prompts_enabled,
        .workspace = workspace_state,
        .bash_state = bash_state,
        .read_ctx = read_ctx,
        .subagent_ctx = subagent_ctx,
        .log_level = log_level,
        .log_file = log_file,
        .http_trace_dir = http_trace_dir,
        .log_per_session = log_per_session,
        .attribution_headers = attribution_headers,
        .startup_warnings = try startup_warnings.toOwnedSlice(a),
        .role_gate = role_gate,
        .active_role = active_role,
        .review_config_block = review_block,
        .compression = .{
            .enabled = cfg.compress,
            .min_bytes_to_compress = cfg.compress_min_bytes,
            .smart_crusher_enabled = cfg.compress_json,
            .log_compressor_enabled = cfg.compress_logs,
            .search_compressor_enabled = cfg.compress_search,
            .diff_compressor_enabled = cfg.compress_diff,
            .code_compressor_enabled = cfg.compress_code,
            .ccr_enabled = cfg.compress_ccr,
        },
        .memory_state = memory_state,
        .memory_guardrail = memory_guardrail,
        .memory_nudge_enabled = cfg.memory_nudge,
        .mcp_client = mcp_client_ptr,
        .mcp_bridge = mcp_bridge_ptr,
        .mcp_code_exec_ctx = mcp_code_exec_ctx_ptr,
        .mcp_code_mode_active = mcp_bridge_ptr != null,
        .arena = arena,
        .tool_search_enabled = cfg.tool_search,
    };
}

// ─── Shim for faux provider ─────────────────────────────────────

fn fauxShim(ctx: ai.registry.StreamCtx) anyerror!void {
    const faux_ptr: *ai.providers.faux.FauxProvider = @ptrCast(@alignCast(ctx.userdata.?));
    try faux_ptr.runSync(ctx.io, ctx.context, ctx.out);
}

/// Shared helper for print and proxy modes: when `--mcp-code-mode` is
/// enabled, the active role permits `code_exec`, a workspace root is
/// available, and at least one `mcp__*` tool was discovered, generate the
/// `.franky/mcp_sdk/` Python package, start the UDS bridge, strip the raw
/// `mcp__*` tools, and append `code_exec`.
///
/// `bridge_allocator` must be a thread-safe allocator that outlives the
/// bridge's accept thread (never the session/resolver arena).
/// `arena` owns the returned tool slice, `sdk_dir`, and `CodeExecCtx`.
/// On best-effort failure (SDK/bridge init/listen/thread failure), logs a
/// diagnostic, leaves `mcp_bridge_ptr.* = null`, and returns `tools`
/// unchanged.
pub fn setupMcpCodeMode(
    arena: std.mem.Allocator,
    bridge_allocator: std.mem.Allocator,
    io: std.Io,
    cfg: *const cli_mod.Config,
    tool_set: role_mod.ToolSet,
    workspace_root: ?[]const u8,
    permission_store: ?*permissions_mod.Store,
    tools: []const at.AgentTool,
    mcp_bridge_ptr: *?*mcp_bridge_mod.McpBridge,
    mcp_code_exec_ctx_ptr: *?*tools_mod.code_exec.CodeExecCtx,
) ![]const at.AgentTool {
    mcp_bridge_ptr.* = null;
    mcp_code_exec_ctx_ptr.* = null;

    if (!cfg.mcp_code_mode) return tools;
    if (!tool_set.allows("code_exec")) {
        ai.log.log(.warn, "mcp-code", "resolve", "--mcp-code-mode requires --role code or full; ignoring", .{});
        return tools;
    }
    const mcp_only = mcpToolsOnly(arena, tools);
    var has_skill_reader = false;
    for (tools) |t| if (std.mem.eql(u8, t.name, "mcp_read_skill")) { has_skill_reader = true; };
    if (mcp_only.len == 0 and !has_skill_reader) {
        ai.log.log(.warn, "mcp-code", "resolve", "--mcp-code-mode set but no MCP tools discovered; ignoring", .{});
        return tools;
    }
    const mcp_ws_root = workspace_root orelse {
        ai.log.log(.warn, "mcp-code", "resolve", "--mcp-code-mode needs a workspace root (PWD); ignoring", .{});
        return tools;
    };

    // Generate the Python SDK (best-effort; failure disables code mode).
    const servers = mcp_sdk_mod.generate(arena, io, mcp_ws_root, mcp_only) catch |err| {
        ai.log.log(.err, "mcp-code", "resolve", "SDK generation failed: {s}; disabling code mode", .{@errorName(err)});
        return tools;
    };

    // Build + populate the bridge, register every discovered tool.
    // The bridge owns allocations made by its background thread, so its
    // parent allocator (and all backing allocations) must outlive the
    // session/config arena. Allocate bridge state from `bridge_allocator`.
    const bridge = mcp_bridge_mod.McpBridge.init(bridge_allocator, io, permission_store, bridge_allocator) catch |err| {
        ai.log.log(.err, "mcp-code", "resolve", "bridge init failed: {s}; disabling code mode", .{@errorName(err)});
        return tools;
    };
    errdefer bridge.deinitSelf();
    for (tools) |t| if (std.mem.eql(u8, t.name, "mcp_read_skill")) {
        const client: *mcp_mod.McpClient = @ptrCast(@alignCast(t.ctx orelse continue));
        bridge.mcp_client = client;
    };
    for (mcp_only) |t| {
        const ctx: *mcp_mod.McpToolCtx = @ptrCast(@alignCast(t.ctx orelse continue));
        bridge.registerTool(ctx) catch {};
    }
    bridge.listen(io) catch |err| {
        ai.log.log(.err, "mcp-code", "resolve", "bridge listen failed: {s}; disabling code mode", .{@errorName(err)});
        bridge.deinitSelf();
        return tools;
    };
    bridge.startServing() catch |err| {
        ai.log.log(.err, "mcp-code", "resolve", "bridge thread start failed: {s}; disabling code mode", .{@errorName(err)});
        bridge.deinitSelf();
        return tools;
    };

    const sdk_dir = std.fs.path.join(arena, &.{ mcp_ws_root, mcp_sdk_mod.sdk_rel_dir }) catch {
        bridge.deinitSelf();
        return tools;
    };
    const ce_ctx = arena.create(tools_mod.code_exec.CodeExecCtx) catch {
        bridge.deinitSelf();
        return tools;
    };
    ce_ctx.* = .{
        .bridge = bridge,
        .workspace_root = mcp_ws_root,
        .sdk_dir = sdk_dir,
        .allow_unsandboxed = false,
    };
    // Complete every fallible allocation before publishing bridge/ctx to
    // the caller. A failure after the listener starts is covered by the
    // bridge errdefer above.
    // Remove raw mcp__* tools from the model's tool list, add code_exec.
    const stripped = try stripMcpTools(arena, tools);
    const out = try arena.alloc(at.AgentTool, stripped.len + 1);
    mcp_bridge_ptr.* = bridge;
    mcp_code_exec_ctx_ptr.* = ce_ctx;
    @memcpy(out[0..stripped.len], stripped);
    out[stripped.len] = tools_mod.code_exec.toolWithCtx(ce_ctx);
    ai.log.log(.info, "mcp-code", "resolve", "code mode active: {d} MCP server(s) via SDK + code_exec", .{servers});
    return out;
}

pub fn validateToolSearchOptions(cfg: *const cli_mod.Config) !void {
    if (cfg.tool_search and cfg.mcp_code_mode) {
        ai.log.log(.err, "tool-search", "setup", "--tool-search=on cannot be combined with --mcp-code-mode", .{});
        return error.ConflictingMcpModes;
    }
}

/// Configure search after discovery and filtering. Copy the tool list so
/// callers can give subagents the original, unmodified tools.
pub fn setupToolSearch(
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: *const cli_mod.Config,
    tools: []const at.AgentTool,
    store: *const permissions_mod.Store,
) !struct { tools: []const at.AgentTool, active: ?*at.ActiveToolSet = null } {
    if (!cfg.tool_search or cfg.mcp_code_mode or
        permissions_mod.Store.autoSetMatches(&store.deny_tools, "tool_search", "{}")) return .{ .tools = tools };

    const combined = try arena.alloc(at.AgentTool, tools.len + 1);
    var deferred: std.ArrayList(at.AgentTool) = .empty;
    var count: usize = 0;
    for (tools) |original| {
        var t = original;
        if (isMcpToolName(t.name)) {
            if (permissions_mod.Store.autoSetMatches(&store.deny_tools, t.name, "{}") or
                (store.auto_enabled and permissions_mod.Store.autoSetMatches(&store.auto_hard_deny, t.name, "{}"))) continue;
            t.defer_loading = true;
            try deferred.append(arena, t);
        }
        combined[count] = t;
        count += 1;
    }
    if (deferred.items.len == 0) {
        ai.log.log(.info, "tool-search", "setup", "no eligible MCP tools; tool_search not registered", .{});
        return .{ .tools = combined[0..count] };
    }
    const active = try arena.create(at.ActiveToolSet);
    active.* = at.ActiveToolSet.init(allocator);
    const ctx = try arena.create(tools_mod.tool_search.ToolSearchCtx);
    ctx.* = .{ .active_tool_set = active, .deferred_tools = deferred.items, .io = io };
    combined[count] = tools_mod.tool_search.toolWithCtx(ctx);
    ai.log.log(.info, "tool-search", "setup", "registered tool_search for {d} deferred MCP tools", .{deferred.items.len});
    return .{ .tools = combined[0 .. count + 1], .active = active };
}

/// True when a tool name carries the `mcp__<server>__<tool>` namespace.
fn isMcpToolName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "mcp__");
}

/// Borrowed-value sub-slice of only the `mcp__*` tools in `tools`,
/// allocated on `allocator` (the resolver arena in practice).
fn mcpToolsOnly(allocator: std.mem.Allocator, tools: []const at.AgentTool) []const at.AgentTool {
    var count: usize = 0;
    for (tools) |t| if (isMcpToolName(t.name)) {
        count += 1;
    };
    if (count == 0) return &.{};
    const out = allocator.alloc(at.AgentTool, count) catch return &.{};
    var i: usize = 0;
    for (tools) |t| {
        if (isMcpToolName(t.name)) {
            out[i] = t;
            i += 1;
        }
    }
    return out;
}

/// Reserve a stable, allocator-owned `std.Io` slot to hand to the MCP
/// OAuth consent sink through its `userdata` parameter.
///
/// The sink signature (`on_authorization_url`) carries no `io`
/// argument, so the handle must travel in `userdata`. Returning the
/// pointer from this helper makes the lifetime explicit: Zig rejects
/// returning the address of a frame local, so the slot is necessarily
/// allocator-owned and stays valid after the registering frame returns.
/// The resolver passes it its arena, which lives for the whole
/// `ResolvedConfig` lifetime.
fn mcpOAuthIoSlot(a: std.mem.Allocator, io: std.Io) !*std.Io {
    const slot = try a.create(std.Io);
    slot.* = io;
    return slot;
}

/// Default MCP OAuth consent sink for terminal modes (TUI/print):
/// print the authorization URL to stderr. The URL carries the PKCE
/// challenge + state — safe to display, never a credential.
fn mcpOAuthStderrSink(
    userdata: ?*anyopaque,
    server_name: []const u8,
    url: []const u8,
    timeout_seconds: u32,
) void {
    writeMcpOAuthPrompt(userdata, std.Io.File.stderr(), server_name, url, timeout_seconds);
}

fn writeMcpOAuthPrompt(
    userdata: ?*anyopaque,
    output: std.Io.File,
    server_name: []const u8,
    url: []const u8,
    timeout_seconds: u32,
) void {
    // A missing userdata would make `.?` panic inside a `void`
    // callback — i.e. take the whole session down over a prompt.
    // Warn and drop the prompt instead.
    const raw = userdata orelse {
        ai.log.log(.warn, "mcp-oauth", "consent", "consent sink for {s} invoked without an io slot", .{server_name});
        return;
    };
    const io_ptr: *std.Io = @ptrCast(@alignCast(raw));
    var buf: [256]u8 = undefined;
    var writer = output.writerStreaming(io_ptr.*, &buf);
    writer.interface.print("franky: authorize MCP server '{s}' (expires in {d}s):\n{s}\n", .{ server_name, timeout_seconds, url }) catch return;
    writer.interface.flush() catch return;
}

/// Return a copy of `tools` with every `mcp__*` entry removed.
fn stripMcpTools(allocator: std.mem.Allocator, tools: []const at.AgentTool) ![]at.AgentTool {
    var out: std.ArrayList(at.AgentTool) = .empty;
    errdefer out.deinit(allocator);
    for (tools) |t| {
        if (!isMcpToolName(t.name)) try out.append(allocator, t);
    }
    return out.toOwnedSlice(allocator);
}

/// Shared MCP tool discovery — called by both `resolve()` (print/proxy modes)
/// and `rpc.zig initSession()` (rpc mode). Parses config files, discovers
/// tools from external servers, and appends them to `base_tools`.
/// Returns the combined tool slice and sets `mcp_client_ptr` if any
/// MCP tools were found. All allocation on `arena`.
/// `mcp_options` carries the OAuth cache-dir + per-mode consent sink;
/// pass `.{}` for the defaults (no sink → the authorization URL is
/// logged).
pub fn discoverMcpTools(
    arena: std.mem.Allocator,
    io: std.Io,
    cfg: *const cli_mod.Config,
    environ_map: *const std.process.Environ.Map,
    base_tools: []const at.AgentTool,
    mcp_client_ptr: *?*mcp_mod.McpClient,
    mcp_options: mcp_mod.client.McpOptions,
) ![]const at.AgentTool {
    mcp_client_ptr.* = null;

    const configs_csv = cfg.mcp_configs orelse return base_tools;
    const config_paths = mcp_mod.splitCsv(arena, configs_csv) catch |err| {
        ai.log.log(.err, "mcp", "discover", "failed to split config paths: {s}", .{@errorName(err)});
        return base_tools;
    };
    if (config_paths.len == 0) return base_tools;

    const mcp_servers = mcp_mod.config.parseConfigs(arena, config_paths, environ_map, io) catch |err| {
        ai.log.log(.err, "mcp", "discover", "failed to parse MCP configs: {s}", .{@errorName(err)});
        return base_tools;
    };
    if (mcp_servers.len == 0) {
        ai.log.log(.warn, "mcp", "discover", "no MCP servers found in config files", .{});
        return base_tools;
    }

    // Resolve the OAuth token cache dir once (env → FRANKY_HOME →
    // HOME fallback; null → cache off, tokens live for the session).
    var opts = mcp_options;
    if (opts.cache_dir == null) {
        opts.cache_dir = mcp_mod.oauth.resolveCacheDir(arena, environ_map) catch null;
    }

    var mcp_cancel: ai.stream.Cancel = .{};
    const mcp_client = try arena.create(mcp_mod.McpClient);
    const mcp_tools = mcp_mod.client.discoverTools(
        arena,
        io,
        mcp_servers,
        environ_map,
        &mcp_cancel,
        mcp_client,
        opts,
    ) catch |err| {
        ai.log.log(.err, "mcp", "discover", "discoverTools failed: {s}", .{@errorName(err)});
        return base_tools;
    };
    mcp_client_ptr.* = mcp_client;

    ai.log.log(.info, "mcp", "discover", "discovered {d} MCP tools from {d} server(s)", .{ mcp_tools.len, mcp_servers.len });
    const extra: usize = if (mcp_client.skills.len > 0) 1 else 0;
    const combined = try arena.alloc(at.AgentTool, base_tools.len + mcp_tools.len + extra);
    @memcpy(combined[0..base_tools.len], base_tools);
    @memcpy(combined[base_tools.len .. base_tools.len + mcp_tools.len], mcp_tools);
    if (extra == 1) combined[combined.len - 1] = tools_mod.mcp_read_skill.toolWithCtx(mcp_client);
    return combined;
}

// ─── Tests ─────────────────────────────────────────────────────

const testing = std.testing;
const test_h = @import("../test_helpers.zig");

test "mcpOAuthIoSlot: slot is allocator-owned and round-trips through the sink" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Register the slot the way `resolve()` does, from a frame that is
    // gone by the time we use it. The pre-fix call site passed
    // `&io_mut` — a pointer into the registering frame, i.e. the same
    // address with a dead lifetime once `resolve()` returned.
    const slot = blk: {
        const stack_local = io;
        const s = try mcpOAuthIoSlot(a, stack_local);
        // The slot must be its own storage, not an alias of the frame
        // local it was seeded from.
        try testing.expect(@intFromPtr(s) != @intFromPtr(&stack_local));
        break :blk s;
    };

    // Exercise the recovered I/O handle with a URL longer than the
    // writer's buffer, without emitting a consent prompt to test stderr.
    const filler: [300]u8 = @splat('x');
    const long_url = "https://as.example/authorize?response_type=code&client_id=cid&state=abc&code_challenge=" ++ filler;
    const expected = "franky: authorize MCP server 'demo' (expires in 30s):\n" ++ long_url ++ "\n";
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = "oauth-prompt.txt";
    {
        const file = try tmp.dir.createFile(io, path, .{});
        defer file.close(io);
        writeMcpOAuthPrompt(slot, file, "demo", long_url, 30);
    }
    const actual = try tmp.dir.readFileAlloc(io, path, a, .limited(expected.len + 1));
    try testing.expectEqualStrings(expected, actual);
}

test "mcpOAuthStderrSink: null userdata warns instead of panicking" {
    // `resolve()` hands the sink an arena-owned io slot, but a caller
    // could reasonably forget it. The sink returns `void` and runs on
    // the discovery thread — an unwrapped `userdata.?` would panic
    // there and take the session down over a prompt.
    mcpOAuthStderrSink(null, "demo", "https://as.example/authorize?state=s", 30);
}

test "resolveLogLevel: CLI flag wins over env" {
    var map = std.process.Environ.Map.init(testing.allocator);
    defer map.deinit();
    try map.put("FRANKY_LOG", "warn");

    const cfg = cli_mod.Config{
        .log_level = "debug",
        .arena = std.heap.ArenaAllocator.init(testing.allocator),
    };
    defer cfg.arena.deinit();

    try testing.expectEqual(ai.log.Level.debug, resolveLogLevel(&cfg, &map));
}

test "resolveLogLevel: env var fallback" {
    var map = std.process.Environ.Map.init(testing.allocator);
    defer map.deinit();
    try map.put("FRANKY_LOG", "info");

    const cfg = cli_mod.Config{
        .arena = std.heap.ArenaAllocator.init(testing.allocator),
    };
    defer cfg.arena.deinit();

    try testing.expectEqual(ai.log.Level.info, resolveLogLevel(&cfg, &map));
}

test "resolveLogLevel: default is warn" {
    var map = std.process.Environ.Map.init(testing.allocator);
    defer map.deinit();

    const cfg = cli_mod.Config{
        .arena = std.heap.ArenaAllocator.init(testing.allocator),
    };
    defer cfg.arena.deinit();

    try testing.expectEqual(ai.log.Level.warn, resolveLogLevel(&cfg, &map));
}

test "isLoopbackBaseUrl detects localhost" {
    try testing.expect(isLoopbackBaseUrl("http://localhost:11434/v1"));
    try testing.expect(isLoopbackBaseUrl("http://127.0.0.1:8000"));
    try testing.expect(isLoopbackBaseUrl("http://[::1]:8080"));
    try testing.expect(!isLoopbackBaseUrl("https://api.example.com"));
    try testing.expect(!isLoopbackBaseUrl(null));
}

test "resolveAnthropicAlias" {
    try testing.expectEqualStrings("claude-sonnet-4-6", resolveAnthropicAlias("sonnet"));
    try testing.expectEqualStrings("claude-opus-4-6", resolveAnthropicAlias("opus"));
    try testing.expectEqualStrings("claude-haiku-4-5", resolveAnthropicAlias("haiku"));
    try testing.expectEqualStrings("custom-model", resolveAnthropicAlias("custom-model"));
}

test "applyEnvOverrides: FRANKY_MCP_CODE_MODE enables mcp_code_mode" {
    var map = std.process.Environ.Map.init(testing.allocator);
    defer map.deinit();
    try map.put("FRANKY_MCP_CODE_MODE", "1");

    var cfg = cli_mod.Config{
        .arena = std.heap.ArenaAllocator.init(testing.allocator),
    };
    defer cfg.arena.deinit();

    try testing.expect(!cfg.mcp_code_mode);
    applyEnvOverrides(&cfg, &map);
    try testing.expect(cfg.mcp_code_mode);
}

test "setupMcpCodeMode: swaps raw mcp__* tools for code_exec and starts bridge" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Scratch workspace dir for `.franky/mcp_sdk/`.
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const ws_root = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp_dir.sub_path });

    var cfg = cli_mod.Config{
        .mcp_code_mode = true,
        .arena = std.heap.ArenaAllocator.init(testing.allocator),
    };
    defer cfg.arena.deinit();

    const dummy_exec = struct {
        fn run(_: *const at.AgentTool, _: std.mem.Allocator, _: std.Io, _: []const u8, _: []const u8, _: *ai.stream.Cancel, _: at.OnUpdate) anyerror!at.ToolResult {
            return .{ .content = &.{}, .is_error = false };
        }
    }.run;

    const mcp_ctx = try a.create(mcp_mod.McpToolCtx);
    mcp_ctx.* = .{
        .url = "http://127.0.0.1:9/mcp",
        .headers = &.{},
        .tool_name = "list_items",
        .description = "List demo items",
        .input_schema_json = "{\"type\":\"object\",\"properties\":{}}",
        .server_name = "demo",
        .environ_map = null,
    };

    const input_tools = [_]at.AgentTool{
        .{
            .name = "read",
            .description = "read",
            .parameters_json = "{}",
            .execute = dummy_exec,
        },
        .{
            .name = "mcp__demo__list_items",
            .description = "List demo items",
            .parameters_json = "{\"type\":\"object\",\"properties\":{}}",
            .execute = dummy_exec,
            .ctx = mcp_ctx,
        },
    };

    // Role `plan` does not allow `code_exec` — must leave tools untouched.
    {
        var bridge: ?*mcp_bridge_mod.McpBridge = null;
        var ce_ctx: ?*tools_mod.code_exec.CodeExecCtx = null;
        const out = try setupMcpCodeMode(
            a,
            testing.allocator,
            io,
            &cfg,
            role_mod.ToolSet.forRole(.plan),
            ws_root,
            null,
            &input_tools,
            &bridge,
            &ce_ctx,
        );
        try testing.expect(bridge == null);
        try testing.expect(ce_ctx == null);
        try testing.expectEqual(@as(usize, 2), out.len);
        try testing.expectEqualStrings("mcp__demo__list_items", out[1].name);
    }

    // Role `code` allows `code_exec` — must strip mcp__*, add code_exec, start bridge, write SDK.
    {
        var bridge: ?*mcp_bridge_mod.McpBridge = null;
        var ce_ctx: ?*tools_mod.code_exec.CodeExecCtx = null;
        const out = try setupMcpCodeMode(
            a,
            testing.allocator,
            io,
            &cfg,
            role_mod.ToolSet.forRole(.code),
            ws_root,
            null,
            &input_tools,
            &bridge,
            &ce_ctx,
        );
        defer if (bridge) |b| b.deinitSelf();

        try testing.expect(bridge != null);
        try testing.expect(ce_ctx != null);
        try testing.expectEqual(@as(usize, 2), out.len);
        try testing.expectEqualStrings("read", out[0].name);
        try testing.expectEqualStrings("code_exec", out[1].name);

        // Generated SDK must exist in <ws_root>/.franky/mcp_sdk/__init__.py.
        const init_py = try std.fs.path.join(a, &.{ ws_root, ".franky", "mcp_sdk", "__init__.py" });
        const contents = try std.Io.Dir.cwd().readFileAlloc(io, init_py, a, .limited(64 * 1024));
        try testing.expect(std.mem.indexOf(u8, contents, "demo") != null);
    }
}
