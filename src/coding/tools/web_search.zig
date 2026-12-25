//! OpenRouter Responses API web search and shared web tool transport.

const std = @import("std");
const ct = @import("../types.zig");
const at = ct.agent.types;
const ai = ct.ai;
const http_mod = @import("../../ai/http.zig");
const common = @import("common.zig");

const responses_endpoint = "https://openrouter.ai/api/v1/responses";
const default_model = "openai/gpt-5.2";

pub const WebSearchCtx = struct {
    api_key: ?[]const u8 = null,
    environ_map: ?*const std.process.Environ.Map = null,
};

// ─── parameters schema ───────────────────────────────────────────

pub const parameters_json: []const u8 =
    \\{
    \\  "type": "object",
    \\  "required": ["query"],
    \\  "properties": {
    \\    "query":       {"type": "string"},
    \\    "max_results": {"type": "integer", "minimum": 1, "maximum": 10, "default": 5}
    \\  },
    \\  "additionalProperties": false
    \\}
;

// ─── tool factories ──────────────────────────────────────────────

pub fn tool() at.AgentTool {
    return .{
        .name = "web_search",
        .description = "Search the web for current information. Returns ranked results with titles, URLs and content snippets.",
        .parameters_json = parameters_json,
        .execution_mode = .parallel,
        .execute = executeSearch,
    };
}

pub fn toolWithCtx(ctx: *const WebSearchCtx) at.AgentTool {
    return .{
        .name = "web_search",
        .description = "Search the web for current information. Returns ranked results with titles, URLs and content snippets.",
        .parameters_json = parameters_json,
        .execution_mode = .parallel,
        .ctx = @ptrCast(@constCast(ctx)),
        .execute = executeSearch,
    };
}

// ─── execute ─────────────────────────────────────────────────────

fn executeSearch(
    self: *const at.AgentTool,
    allocator: std.mem.Allocator,
    io: std.Io,
    _: []const u8,
    args_json: []const u8,
    cancel: *ai.stream.Cancel,
    _: at.OnUpdate,
) anyerror!at.ToolResult {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const json_to_parse = common.repairConcatJson(arena.allocator(), args_json) orelse args_json;
    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), json_to_parse, .{});
    const root = parsed.value;

    if (root != .object) return common.toolError(allocator, "invalid_args", "expected a JSON object");
    const query_v = root.object.get("query") orelse
        return common.toolError(allocator, "invalid_args", "missing query");
    if (query_v != .string) return common.toolError(allocator, "invalid_args", "query must be a string");
    const query = query_v.string;

    const max_results: u32 = if (root.object.get("max_results")) |v|
        if (v == .integer and v.integer >= 1 and v.integer <= 10) @intCast(v.integer) else 5
    else
        5;

    return runServerTool(allocator, io, cancel, ctxFromSelf(self), "web_search", query, max_results, parseSearchResponse);
}

fn buildRequest(allocator: std.mem.Allocator, model: []const u8, comptime name: []const u8, target: []const u8, max_results: u32) ![]u8 {
    const is_search = comptime std.mem.eql(u8, name, "web_search");
    const instructions = if (is_search)
        "Use web search for the supplied query. Return at most the requested number of results with titles, URLs and brief snippets. Do not invent results."
    else
        "Use web fetch on exactly the supplied URL. Return the page title and main text as faithfully as possible. Report any fetch failure; do not invent page content.";
    const input = if (is_search)
        try std.fmt.allocPrint(allocator, "Result limit: {d}\nSearch query: {s}", .{ max_results, target })
    else
        try std.fmt.allocPrint(allocator, "URL to fetch: {s}", .{target});
    defer allocator.free(input);
    return std.json.Stringify.valueAlloc(allocator, .{
        .model = model,
        .instructions = instructions,
        .input = input,
        .tools = .{.{
            .type = "openrouter:" ++ name,
            .parameters = if (is_search) .{ .max_results = max_results, .max_total_results = max_results } else .{ .max_uses = 1 },
        }},
    }, .{});
}

pub fn runServerTool(allocator: std.mem.Allocator, io: std.Io, cancel: *ai.stream.Cancel, ctx: ?*const WebSearchCtx, comptime name: []const u8, target: []const u8, max_results: u32, comptime parseOllama: fn (std.mem.Allocator, []const u8, []const u8) anyerror!at.ToolResult) !at.ToolResult {
    const environ_map = if (ctx) |c| c.environ_map else null;
    const api_key = resolveApiKey(ctx) orelse {
        const is_search = comptime std.mem.eql(u8, name, "web_search");
        const body = try std.json.Stringify.valueAlloc(allocator, if (is_search)
            .{ .query = target, .max_results = max_results }
        else
            .{ .url = target }, .{});
        defer allocator.free(body);
        const ollama_key = if (environ_map) |env| nonEmpty(env.get("OLLAMA_API_KEY")) else null;
        const resp = doPost(allocator, io, cancel, "https://ollama.com/api/" ++ name, ollama_key, body, environ_map) catch |e| {
            if (e == error.Unauthorized) return common.toolError(allocator, name, "Ollama rejected the web tool request (401/403); check OLLAMA_API_KEY");
            return httpError(allocator, name, e);
        };
        defer allocator.free(resp);
        return parseOllama(allocator, resp, target);
    };
    const model = if (environ_map) |env| nonEmpty(env.get("OPENROUTER_WEB_MODEL")) orelse default_model else default_model;
    const body = try buildRequest(allocator, model, name, target, max_results);
    defer allocator.free(body);
    const resp = doPost(allocator, io, cancel, responses_endpoint, api_key, body, environ_map) catch |e|
        return httpError(allocator, name, e);
    defer allocator.free(resp);
    return parseResponse(allocator, resp, name ++ "_parse");
}

// ─── HTTP transport (shared with web_fetch) ──────────────────────

/// POST `body` to `url` with optional Bearer auth. Returns the owned
/// response body on success; propagates transport errors to caller.
/// Caller frees the returned slice.
pub fn doPost(
    allocator: std.mem.Allocator,
    io: std.Io,
    cancel: *ai.stream.Cancel,
    url: []const u8,
    api_key: ?[]const u8,
    body: []const u8,
    environ_map: ?*const std.process.Environ.Map,
) ![]u8 {
    var client = http_mod.Client{ .allocator = allocator, .io = io };
    var proxy_arena: ?std.heap.ArenaAllocator = null;
    defer {
        client.deinit();
        if (proxy_arena) |*a| a.deinit();
    }

    if (environ_map) |em| {
        proxy_arena = try http_mod.setupClientFromEnv(&client, allocator, em);
    }

    var bw = std.Io.Writer.Allocating.init(allocator);
    defer bw.deinit();

    // Build auth header value into a stack buffer (key ≤ 256 bytes is safe).
    var auth_buf: [280]u8 = undefined;
    var headers_buf: [3]std.http.Header = undefined;
    var n_headers: usize = 0;
    if (api_key) |k| {
        const auth_val = std.fmt.bufPrint(&auth_buf, "Bearer {s}", .{k}) catch
            return error.ApiKeyTooLong;
        headers_buf[n_headers] = .{ .name = "authorization", .value = auth_val };
        n_headers += 1;
    }
    headers_buf[n_headers] = .{ .name = "content-type", .value = "application/json" };
    n_headers += 1;
    headers_buf[n_headers] = .{ .name = "accept", .value = "application/json" };
    n_headers += 1;

    var phase_info: http_mod.PhaseInfo = .{};
    const result = http_mod.fetchWithRetryAndTimeoutsAndHooksAndPhases(
        &client,
        .{
            .location = .{ .url = url },
            .method = .POST,
            .payload = body,
            .extra_headers = headers_buf[0..n_headers],
        },
        &bw,
        cancel,
        .{ .max_retries = 1 },
        .{ .connect_ms = 5_000, .upload_ms = 10_000, .first_byte_ms = 15_000, .event_gap_ms = 0 },
        .{},
        &phase_info,
    ) catch |e| {
        if (phase_info.timed_out_phase != .none) return error.Timeout;
        return e;
    };

    const status: u16 = @backingInt(result.status);
    if (status == 401 or status == 403) return error.Unauthorized;
    if (status == 429) return error.RateLimited;
    if (status >= 400) return error.HttpErrorStatus;

    return allocator.dupe(u8, bw.written());
}

// ─── response parsing ─────────────────────────────────────────────

fn parseSearchResponse(
    allocator: std.mem.Allocator,
    body: []const u8,
    query: []const u8,
) !at.ToolResult {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), body, .{}) catch
        return common.toolError(allocator, "web_search_parse", "invalid JSON response from provider");

    const root = parsed.value;
    if (root != .object)
        return common.toolError(allocator, "web_search_parse", "unexpected response shape");

    const results_v = root.object.get("results") orelse
        return common.toolError(allocator, "web_search_parse", "missing `results` in response");
    if (results_v != .array)
        return common.toolError(allocator, "web_search_parse", "`results` is not an array");

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    {
        const hdr = try std.fmt.allocPrint(allocator, "Search results for: {s}\n\n", .{query});
        defer allocator.free(hdr);
        try out.appendSlice(allocator, hdr);
    }

    for (results_v.array.items, 0..) |r, i| {
        if (r != .object) continue;
        const title = strField(r, "title");
        const url = strField(r, "url");
        const content = strField(r, "content");
        const entry = try std.fmt.allocPrint(allocator, "[{d}] {s}\nURL: {s}\n{s}\n\n", .{ i + 1, title, url, content });
        defer allocator.free(entry);
        try out.appendSlice(allocator, entry);
    }
    if (results_v.array.items.len == 0) {
        try out.appendSlice(allocator, "(no results)\n");
    }

    return makeTextResult(allocator, out.items);
}

fn parseResponse(allocator: std.mem.Allocator, body: []const u8, code: []const u8) !at.ToolResult {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), body, .{}) catch
        return common.toolError(allocator, code, "invalid JSON from OpenRouter");
    const root = parsed.value;
    if (root == .object) {
        if (root.object.get("error")) |err| {
            if (err != .null) {
                const message = strField(err, "message");
                return common.toolError(allocator, code, if (message.len > 0) message else "OpenRouter returned an error");
            }
        }
        if (root.object.get("output")) |output| {
            if (output == .array) {
                // Use the final message, not intermediate server-tool events.
                var i = output.array.items.len;
                while (i > 0) {
                    i -= 1;
                    const item = output.array.items[i];
                    if (!std.mem.eql(u8, strField(item, "type"), "message")) continue;
                    const content = item.object.get("content") orelse break;
                    if (content != .array) break;
                    var text: std.ArrayList(u8) = .empty;
                    defer text.deinit(allocator);
                    for (content.array.items) |part| {
                        if (!std.mem.eql(u8, strField(part, "type"), "output_text")) continue;
                        const chunk = strField(part, "text");
                        if (chunk.len == 0) continue;
                        if (text.items.len != 0) try text.append(allocator, '\n');
                        try text.appendSlice(allocator, chunk);
                    }
                    if (text.items.len != 0) return makeTextResult(allocator, text.items);
                    break;
                }
            }
        }
    }
    return common.toolError(allocator, code, "OpenRouter returned no final output text");
}

pub fn ctxFromSelf(self: *const at.AgentTool) ?*const WebSearchCtx {
    const raw = self.ctx orelse return null;
    return @ptrCast(@alignCast(raw));
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len > 0) text else null;
}

fn resolveApiKey(ctx: ?*const WebSearchCtx) ?[]const u8 {
    const c = ctx orelse return null;
    if (nonEmpty(c.api_key)) |key| return key;
    const env = c.environ_map orelse return null;
    return nonEmpty(env.get("OPENROUTER_KEY")) orelse nonEmpty(env.get("OPENROUTER_API_KEY"));
}

pub fn strField(v: std.json.Value, key: []const u8) []const u8 {
    if (v != .object) return "";
    const f = v.object.get(key) orelse return "";
    return if (f == .string) f.string else "";
}

pub fn makeTextResult(allocator: std.mem.Allocator, text: []const u8) !at.ToolResult {
    const owned = try allocator.dupe(u8, text);
    errdefer allocator.free(owned);
    const arr = try allocator.alloc(ai.types.ContentBlock, 1);
    arr[0] = .{ .text = .{ .text = owned } };
    return .{ .content = arr };
}

pub fn httpError(allocator: std.mem.Allocator, code: []const u8, e: anyerror) !at.ToolResult {
    const msg: []const u8 = switch (e) {
        error.Unauthorized => "OpenRouter rejected the web tool request (401/403); check your API key and workspace permissions",
        error.RateLimited => "rate limited — back off and retry",
        error.Timeout => "request timed out",
        error.ApiKeyTooLong => "API key exceeds 256 bytes",
        else => return common.toolError(allocator, code, @errorName(e)),
    };
    return common.toolError(allocator, code, msg);
}

// ─── tests ───────────────────────────────────────────────────────

const testing = std.testing;

test "OpenRouter web tools serialize distinct server tool requests" {
    const gpa = testing.allocator;
    const search = try buildRequest(gpa, "example/model", "web_search", "zig news", 3);
    defer gpa.free(search);
    try testing.expect(std.mem.indexOf(u8, search, "\"type\":\"openrouter:web_search\"") != null);
    try testing.expect(std.mem.indexOf(u8, search, "\"max_results\":3") != null);
    const fetch = try buildRequest(gpa, "example/model", "web_fetch", "https://example.com", 0);
    defer gpa.free(fetch);
    try testing.expect(std.mem.indexOf(u8, fetch, "\"type\":\"openrouter:web_fetch\"") != null);
    try testing.expect(std.mem.indexOf(u8, fetch, "https://example.com") != null);
    try testing.expect(std.mem.indexOf(u8, fetch, "max_results") == null);
}

test "OpenRouter web tools return final message text" {
    const gpa = testing.allocator;
    const body =
        \\{"output":[{"type":"message","content":[{"type":"output_text","text":"intermediate"}]},
        \\{"type":"message","content":[{"type":"output_text","text":"final"},{"type":"output_text","text":"source"}]}]}
    ;
    var result = try parseResponse(gpa, body, "web_search_parse");
    defer result.deinit(gpa);
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("final\nsource", result.content[0].text.text);
}

test "OpenRouter web tools reject missing output" {
    var result = try parseResponse(testing.allocator, "{\"output\":[]}", "web_fetch_parse");
    defer result.deinit(testing.allocator);
    try testing.expect(result.is_error);
}

test "OpenRouter web credentials prefer explicit key then profile environment spelling" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("OLLAMA_API_KEY", "not-used");
    var ctx = WebSearchCtx{ .environ_map = &env };
    try testing.expect(resolveApiKey(&ctx) == null);
    try env.put("OPENROUTER_API_KEY", "standard");
    try testing.expectEqualStrings("standard", resolveApiKey(&ctx).?);
    try env.put("OPENROUTER_KEY", "profile");
    try testing.expectEqualStrings("profile", resolveApiKey(&ctx).?);
    ctx.api_key = "explicit";
    try testing.expectEqualStrings("explicit", resolveApiKey(&ctx).?);
}

test "tool: name and schema are correct" {
    const t = tool();
    try testing.expectEqualStrings("web_search", t.name);
    try testing.expect(std.mem.indexOf(u8, t.parameters_json, "\"query\"") != null);
    try testing.expect(std.mem.indexOf(u8, t.parameters_json, "max_results") != null);
}

test "parseSearchResponse: formats results correctly" {
    const gpa = testing.allocator;
    const body =
        \\{"results":[
        \\  {"title":"Ollama","url":"https://ollama.com","content":"Run models locally."},
        \\  {"title":"Blog","url":"https://ollama.com/blog","content":"Latest news."}
        \\]}
    ;
    var res = try parseSearchResponse(gpa, body, "ollama");
    defer res.deinit(gpa);
    try testing.expect(!res.is_error);
    const text = res.content[0].text.text;
    try testing.expect(std.mem.indexOf(u8, text, "Search results for: ollama") != null);
    try testing.expect(std.mem.indexOf(u8, text, "[1] Ollama") != null);
    try testing.expect(std.mem.indexOf(u8, text, "https://ollama.com") != null);
    try testing.expect(std.mem.indexOf(u8, text, "[2] Blog") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Run models locally.") != null);
}

test "parseSearchResponse: empty results array" {
    const gpa = testing.allocator;
    var res = try parseSearchResponse(gpa, "{\"results\":[]}", "nothing");
    defer res.deinit(gpa);
    try testing.expect(!res.is_error);
    try testing.expect(std.mem.indexOf(u8, res.content[0].text.text, "(no results)") != null);
}

test "parseSearchResponse: invalid JSON returns error result" {
    const gpa = testing.allocator;
    var res = try parseSearchResponse(gpa, "not json", "q");
    defer res.deinit(gpa);
    try testing.expect(res.is_error);
    try testing.expect(std.mem.indexOf(u8, res.content[0].text.text, "web_search_parse") != null);
}
