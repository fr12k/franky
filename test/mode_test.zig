//! Mode integration tests — `--mode print`, `--mode rpc`, `--mode proxy`.
//!
//! Spawns the `franky` binary as a subprocess with `--provider faux`,
//! exercises each mode driver, and asserts correct response shape.
//!
//! v2.18 — new; fills a test-coverage gap identified in the deep-code audit.

const std = @import("std");
const testing = std.testing;
const franky = @import("franky");

/// Locate the `franky` binary relative to the repo root.
fn findBin(io: std.Io) ?[]const u8 {
    const paths = [_][]const u8{"zig-out/bin/franky"};
    for (paths) |p| {
        std.Io.Dir.cwd().access(io, p, .{}) catch continue;
        return p;
    }
    return null;
}

test "mode print: --provider faux prints response to stdout" {
    var threaded = franky.test_helpers.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    const bin = findBin(io) orelse return error.SkipZigTest;

    const result = std.process.run(gpa, io, .{
        .argv = &.{ bin, "--provider", "faux", "--mode", "print", "hello" },
        .stdout_limit = std.Io.Limit.limited(64 * 1024),
        .stderr_limit = std.Io.Limit.limited(64 * 1024),
    }) catch return error.SkipZigTest;
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try testing.expect(result.term == .exited and result.term.exited == 0);

    // Default text mode retains the exact streamed response and final newline.
    try testing.expectEqualStrings("you said: hello\n", result.stdout);
}

fn runPrintWithEnv(
    gpa: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    env: *const std.process.Environ.Map,
) !std.process.RunResult {
    return std.process.run(gpa, io, .{
        .argv = argv,
        .environ_map = env,
        .stdout_limit = std.Io.Limit.limited(64 * 1024),
        .stderr_limit = std.Io.Limit.limited(64 * 1024),
    });
}

fn expectJsonField(object: std.json.ObjectMap, key: []const u8) !std.json.Value {
    return object.get(key) orelse {
        std.debug.print("missing JSON result field: {s}\n", .{key});
        return error.TestExpectedEqual;
    };
}

test "mode print: JSON result contains all fields and Unicode round-trips" {
    var threaded = franky.test_helpers.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;
    const bin = findBin(io) orelse return error.SkipZigTest;
    const response = "quote: \"\nline two — ✓";
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("FRANKY_FAUX_RESPONSE", response);
    const result = runPrintWithEnv(gpa, io, &.{
        bin, "--provider", "faux", "--no-session", "--output-format", "json", "hello",
    }, &env) catch return error.SkipZigTest;
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try testing.expect(result.term == .exited and result.term.exited == 0);
    try testing.expectEqual(@as(u8, '\n'), result.stdout[result.stdout.len - 1]);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.stdout, "\n"));
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, result.stdout, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try testing.expectEqualStrings("result", (try expectJsonField(object, "type")).string);
    try testing.expectEqualStrings("success", (try expectJsonField(object, "subtype")).string);
    try testing.expect(!(try expectJsonField(object, "is_error")).bool);
    try testing.expectEqualStrings(response, (try expectJsonField(object, "result")).string);
    try testing.expectEqualStrings("", (try expectJsonField(object, "session_id")).string);
    try testing.expectEqualStrings("faux-1", (try expectJsonField(object, "model")).string);
    try testing.expectEqual(@as(i64, 1), (try expectJsonField(object, "num_turns")).integer);
    try testing.expect((try expectJsonField(object, "duration_ms")).integer >= 0);
    try testing.expect((try expectJsonField(object, "duration_api_ms")).integer >= 0);
    try testing.expectEqual(@as(f64, 0.0105), (try expectJsonField(object, "total_cost_usd")).float);
    try testing.expect(!(try expectJsonField(object, "has_unknown_cost")).bool);
    const usage = (try expectJsonField(object, "usage")).object;
    try testing.expectEqual(@as(i64, 15), (try expectJsonField(usage, "input_tokens")).integer);
    try testing.expectEqual(@as(i64, 7), (try expectJsonField(usage, "output_tokens")).integer);
    try testing.expectEqual(@as(i64, 3), (try expectJsonField(usage, "cache_read_input_tokens")).integer);
    try testing.expectEqual(@as(i64, 2), (try expectJsonField(usage, "cache_creation_input_tokens")).integer);
}

test "mode print: JSON result cost equals persisted cost-state" {
    var threaded = franky.test_helpers.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;
    const bin = findBin(io) orelse return error.SkipZigTest;
    const dir_path = try std.fmt.allocPrint(gpa, "/tmp/franky-print-json-{d}", .{franky.ai.stream.nowMillis()});
    defer gpa.free(dir_path);
    defer std.Io.Dir.cwd().deleteTree(io, dir_path) catch {};
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const result = runPrintWithEnv(gpa, io, &.{
        bin, "--provider", "faux", "--session-dir", dir_path, "--output-format", "json", "hello",
    }, &env) catch return error.SkipZigTest;
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try testing.expect(result.term == .exited and result.term.exited == 0);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, result.stdout, .{});
    defer parsed.deinit();
    const session_id = parsed.value.object.get("session_id").?.string;
    const transcript_path = try std.fs.path.join(gpa, &.{ dir_path, session_id, "transcript.jsonl" });
    defer gpa.free(transcript_path);
    var file = try std.Io.Dir.cwd().openFile(io, transcript_path, .{});
    defer file.close(io);
    const bytes = try gpa.alloc(u8, @intCast(try file.length(io)));
    defer gpa.free(bytes);
    _ = try file.readPositionalAll(io, bytes, 0);
    var cost_state: ?std.json.Parsed(std.json.Value) = null;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const record = try std.json.parseFromSlice(std.json.Value, gpa, line, .{});
        defer record.deinit();
        if (record.value.object.get("type")) |kind| {
            if (kind == .string and std.mem.eql(u8, kind.string, "cost-state")) {
                cost_state = try std.json.parseFromSlice(std.json.Value, gpa, line, .{});
            }
        }
    }
    defer if (cost_state) |*value| value.deinit();
    try testing.expect(cost_state != null);
    try testing.expectEqual(
        parsed.value.object.get("total_cost_usd").?.float,
        cost_state.?.value.object.get("totalCostUSD").?.float,
    );
}

test "mode print: JSON result reports agent errors and max turns" {
    var threaded = franky.test_helpers.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;
    const bin = findBin(io) orelse return error.SkipZigTest;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("FRANKY_FAUX_ERROR", "scripted failure");
    const failed = runPrintWithEnv(gpa, io, &.{
        bin, "--provider", "faux", "--no-session", "--output-format", "json", "hello",
    }, &env) catch return error.SkipZigTest;
    defer gpa.free(failed.stdout);
    defer gpa.free(failed.stderr);
    try testing.expect(failed.term == .exited and failed.term.exited == 1);
    const failure = try std.json.parseFromSlice(std.json.Value, gpa, failed.stdout, .{});
    defer failure.deinit();
    try testing.expectEqualStrings("error_during_execution", failure.value.object.get("subtype").?.string);
    try testing.expect(failure.value.object.get("is_error").?.bool);
    try testing.expectEqualStrings("", failure.value.object.get("result").?.string);
    env.deinit();
    env = std.process.Environ.Map.init(gpa);
    try env.put("FRANKY_FAUX_TOOL_LOOP", "1");
    const capped = runPrintWithEnv(gpa, io, &.{
        bin, "--provider", "faux", "--no-session", "--max-turns", "1", "--output-format", "json", "hello",
    }, &env) catch return error.SkipZigTest;
    defer gpa.free(capped.stdout);
    defer gpa.free(capped.stderr);
    try testing.expect(capped.term == .exited and capped.term.exited == 1);
    const maximum = try std.json.parseFromSlice(std.json.Value, gpa, capped.stdout, .{});
    defer maximum.deinit();
    try testing.expectEqualStrings("error_max_turns", maximum.value.object.get("subtype").?.string);
    try testing.expect(maximum.value.object.get("is_error").?.bool);
    try testing.expectEqual(@as(i64, 1), maximum.value.object.get("num_turns").?.integer);
}

test "mode print: profile output_format is overridable and unknown CLI values exit 2" {
    var threaded = franky.test_helpers.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;
    const bin = findBin(io) orelse return error.SkipZigTest;
    const dir_path = try std.fmt.allocPrint(gpa, "/tmp/franky-print-profile-{d}", .{franky.ai.stream.nowMillis()});
    defer gpa.free(dir_path);
    defer std.Io.Dir.cwd().deleteTree(io, dir_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir_path);
    const settings_path = try std.fs.path.join(gpa, &.{ dir_path, "settings.json" });
    defer gpa.free(settings_path);
    var file = try std.Io.Dir.cwd().createFile(io, settings_path, .{});
    var write_buffer: [256]u8 = undefined;
    var writer = file.writer(io, &write_buffer);
    try writer.interface.writeAll("{\"profiles\":{\"json-test\":{\"output_format\":\"json\"}}}");
    try writer.interface.flush();
    file.close(io);
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("FRANKY_HOME", dir_path);
    const json_result = runPrintWithEnv(gpa, io, &.{ bin, "--provider", "faux", "--no-session", "--profile", "json-test", "hello" }, &env) catch return error.SkipZigTest;
    defer gpa.free(json_result.stdout);
    defer gpa.free(json_result.stderr);
    try testing.expectEqual(@as(u8, '{'), json_result.stdout[0]);
    const text_result = runPrintWithEnv(gpa, io, &.{ bin, "--provider", "faux", "--no-session", "--profile", "json-test", "--output-format", "text", "hello" }, &env) catch return error.SkipZigTest;
    defer gpa.free(text_result.stdout);
    defer gpa.free(text_result.stderr);
    try testing.expectEqualStrings("you said: hello\n", text_result.stdout);
    const invalid = runPrintWithEnv(gpa, io, &.{ bin, "--output-format", "yaml" }, &env) catch return error.SkipZigTest;
    defer gpa.free(invalid.stdout);
    defer gpa.free(invalid.stderr);
    try testing.expect(invalid.term == .exited and invalid.term.exited == 2);
    try testing.expectEqualStrings("", invalid.stdout);
}

test "mode rpc: faux provider responds to JSON-RPC prompt request" {
    var threaded = franky.test_helpers.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    const bin = findBin(io) orelse return error.SkipZigTest;

    var child = std.process.spawn(io, .{
        .argv = &.{ bin, "--provider", "faux", "--mode", "rpc" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return error.SkipZigTest;
    defer child.kill(io);

    // Write an LSP-framed JSON-RPC prompt request.
    const body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"prompt\",\"params\":{\"text\":\"hello\"}}";
    const header = try std.fmt.allocPrint(gpa, "Content-Length: {d}\r\n\r\n", .{body.len});
    defer gpa.free(header);
    const frame = try std.fmt.allocPrint(gpa, "{s}{s}", .{ header, body });
    defer gpa.free(frame);

    try child.stdin.?.writeStreamingAll(io, frame);
    child.stdin.?.close(io);
    child.stdin = null;

    var read_buf: [4096]u8 = undefined;
    var rs = child.stdout.?.readerStreaming(io, &.{});
    var total: usize = 0;
    while (total < read_buf.len) {
        var vecs: [1][]u8 = .{read_buf[total..]};
        const n = rs.interface.readVec(&vecs) catch |e| switch (e) {
            error.EndOfStream => break,
            else => |err| return err,
        };
        if (n == 0) break;
        total += n;
    }
    const n = total;
    child.stdout.?.close(io);
    child.stdout = null;

    const term = try child.wait(io);
    try testing.expect(term == .exited and term.exited == 0);

    const response = read_buf[0..n];
    try testing.expect(response.len > 0);
    try testing.expect(std.mem.startsWith(u8, response, "Content-Length:"));
    try testing.expect(std.mem.indexOf(u8, response, "jsonrpc") != null);
    try testing.expect(std.mem.indexOf(u8, response, "\"id\":") != null);
}

test "mode proxy: faux provider serves POST /prompt and GET /transcript" {
    var threaded = franky.test_helpers.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    const bin = findBin(io) orelse return error.SkipZigTest;

    const proxy_port: u16 = 18787;
    const port_str = try std.fmt.allocPrint(gpa, "{d}", .{proxy_port});
    defer gpa.free(port_str);

    // Spawn the proxy subprocess.
    var child = std.process.spawn(io, .{
        .argv = &.{ bin, "--provider", "faux", "--mode", "proxy", "--proxy-port", port_str },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return error.SkipZigTest;
    defer child.kill(io);

    // A bound socket can still be serving only the OAuth startup UI.
    // Wait for the normal proxy's health route before sending the prompt.
    const deadline = franky.ai.stream.nowMillis() + 5_000;
    while (!proxyReady(io, proxy_port)) {
        if (franky.ai.stream.nowMillis() >= deadline) return error.ProxyNotReady;
        try std.Io.sleep(io, .{ .nanoseconds = 100_000_000 }, .real);
    }

    // POST /prompt — plain-text body.
    {
        var addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", proxy_port) catch return error.SkipZigTest;
        var sse_stream = std.Io.net.IpAddress.connect(&addr, io, .{ .mode = .stream }) catch return error.SkipZigTest;

        const post_body = "hello from proxy test";
        const post_req = try std.fmt.allocPrint(
            gpa,
            "POST /prompt HTTP/1.1\r\nHost: localhost\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ post_body.len, post_body },
        );
        defer gpa.free(post_req);

        var write_buf: [256]u8 = undefined;
        var w = sse_stream.writer(io, &write_buf);
        try w.interface.writeAll(post_req);
        try w.interface.flush();

        var read_buf: [4096]u8 = undefined;
        var total: usize = 0;
        var r = sse_stream.reader(io, &.{});
        while (total < read_buf.len) {
            var vecs: [1][]u8 = .{read_buf[total..]};
            const n = r.interface.readVec(&vecs) catch |e| switch (e) {
                error.EndOfStream => break,
                else => return e,
            };
            if (n == 0) break;
            total += n;
        }
        sse_stream.close(io);

        const response = read_buf[0..total];
        try testing.expect(response.len > 0);
        try testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200") != null);
        try testing.expect(std.mem.indexOf(u8, response, "ok") != null);
        try testing.expect(std.mem.indexOf(u8, response, "true") != null);
    }

    // GET /transcript — should return JSON with "messages".
    {
        var addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", proxy_port) catch return error.SkipZigTest;
        var trans_stream = std.Io.net.IpAddress.connect(&addr, io, .{ .mode = .stream }) catch return error.SkipZigTest;
        defer trans_stream.close(io);

        const get_req = "GET /transcript HTTP/1.1\r\nHost: localhost\r\n\r\n";
        var write_buf: [256]u8 = undefined;
        var w = trans_stream.writer(io, &write_buf);
        try w.interface.writeAll(get_req);
        try w.interface.flush();

        var trans_buf: [4096]u8 = undefined;
        var total: usize = 0;
        var r = trans_stream.reader(io, &.{});
        while (total < trans_buf.len) {
            var vecs: [1][]u8 = .{trans_buf[total..]};
            const n = r.interface.readVec(&vecs) catch |e| switch (e) {
                error.EndOfStream => break,
                else => return e,
            };
            if (n == 0) break;
            total += n;
        }
        const transcript_resp = trans_buf[0..total];
        try testing.expect(transcript_resp.len > 0);
        try testing.expect(std.mem.indexOf(u8, transcript_resp, "HTTP/1.1 200") != null);
        try testing.expect(std.mem.indexOf(u8, transcript_resp, "messages") != null);
    }
}

fn proxyReady(io: std.Io, port: u16) bool {
    const addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", port) catch return false;
    var stream = std.Io.net.IpAddress.connect(&addr, io, .{ .mode = .stream }) catch return false;
    defer stream.close(io);
    var writer = stream.writer(io, &.{});
    writer.interface.writeAll("GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n") catch return false;
    writer.interface.flush() catch return false;
    var buf: [64]u8 = undefined;
    var reader = stream.reader(io, &buf);
    const status = reader.interface.take("HTTP/1.1 200 ".len) catch return false;
    return std.mem.eql(u8, status, "HTTP/1.1 200 ");
}
