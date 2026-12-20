//! Session persistence — §H of the spec.
//!
//! Types + convenience save/load on top of the I/O layer
//! (`persistence.zig`). Re-exports every public symbol from
//! persistence so external consumers don't need to know about
//! the file split.

const std = @import("std");
const builtin = @import("builtin");
const ai = struct {
    pub const types = @import("../../ai/types.zig");
};
const agent_mod = @import("../../agent/mod.zig");
const object_store = @import("object_store.zig");

const p = @import("persistence.zig");

pub const current_session_version = p.current_session_version;
pub const current_transcript_version = p.current_transcript_version;
pub const Ulid = p.Ulid;
pub const SessionHeader = p.SessionHeader;
pub const IncrementalSave = p.IncrementalSave;
pub const newUlid = p.newUlid;
pub const writeSessionHeader = p.writeSessionHeader;
pub const readSessionHeader = p.readSessionHeader;
pub const freeSessionHeader = p.freeSessionHeader;
pub const writeTranscript = p.writeTranscript;
pub const readTranscript = p.readTranscript;
pub const writeBranchTranscript = p.writeBranchTranscript;
pub const readBranchTranscript = p.readBranchTranscript;
pub const sha256Hex = p.sha256Hex;
pub const appendContentBlockJson = p.appendContentBlockJson;
pub const atomicWrite = p.atomicWrite;
pub const readWholeFile = p.readWholeFile;
pub const crockford = p.crockford;
pub const SessionMigrationError = p.SessionMigrationError;
pub const MigratedSession = p.MigratedSession;
pub const migrateSessionIfNeeded = p.migrateSessionIfNeeded;
pub const assertRefsInKeep = p.assertRefsInKeep;

// ─── Session factory (§3.2) ────────────────────────────────────────
pub const create = @import("create.zig");
pub const SessionState = create.SessionState;
pub const ProviderInfo = create.ProviderInfo;

/// Convenience: top-level save/load.
pub const Session = struct {
    header: SessionHeader,
    transcript: agent_mod.loop.Transcript,

    pub fn deinit(self: *Session, allocator: std.mem.Allocator) void {
        freeSessionHeader(allocator, self.header);
        self.transcript.deinit();
    }
};

/// Write both `session.json` and `transcript.jsonl` atomically under
/// `<parent_dir>/<session_id>/`. The directory is created if missing.
pub fn save(
    allocator: std.mem.Allocator,
    io: std.Io,
    parent_dir: []const u8,
    header: SessionHeader,
    transcript: *const agent_mod.loop.Transcript,
    cost_state: ?*const ai.types.CostState,
) !void {
    const session_dir = try std.fs.path.join(allocator, &.{ parent_dir, header.id });
    defer allocator.free(session_dir);

    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, session_dir) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => return e,
    };

    try writeSessionHeader(allocator, io, session_dir, header);
    try writeTranscript(allocator, io, session_dir, transcript, header.active_branch, cost_state, header.id);
}

/// Load a session from `<parent_dir>/<session_id>/`. Caller owns the
/// returned `Session`.
pub fn load(
    allocator: std.mem.Allocator,
    io: std.Io,
    parent_dir: []const u8,
    session_id: []const u8,
) !Session {
    const session_dir = try std.fs.path.join(allocator, &.{ parent_dir, session_id });
    defer allocator.free(session_dir);

    const header = try readSessionHeader(allocator, io, session_dir);
    errdefer freeSessionHeader(allocator, header);
    const transcript = try readTranscript(allocator, io, session_dir);
    return .{ .header = header, .transcript = transcript };
}

// ─── tests ────────────────────────────────────────────────────────

const testing = std.testing;
const test_h = @import("../../test_helpers.zig");

test "ULID renders 26 Crockford-base32 chars" {
    var prng = std.Random.DefaultPrng.init(0);
    const u = newUlid(0x0192345678, prng.random());
    try testing.expectEqual(@as(usize, 26), u.asSlice().len);
    for (u.asSlice()) |c| {
        const in_set = std.mem.indexOfScalar(u8, crockford, c) != null;
        try testing.expect(in_set);
    }
}

test "session round-trips through disk" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    const base = "/tmp/franky_session_test";
    _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};

    try std.Io.Dir.cwd().createDirPath(io, base);

    var transcript = agent_mod.loop.Transcript.init(gpa);
    defer transcript.deinit();

    {
        const content = try gpa.alloc(ai.types.ContentBlock, 1);
        content[0] = .{ .text = .{ .text = try gpa.dupe(u8, "hi") } };
        try transcript.append(.{ .role = .user, .content = content, .timestamp = 1000 });
    }
    {
        const content = try gpa.alloc(ai.types.ContentBlock, 2);
        content[0] = .{ .text = .{ .text = try gpa.dupe(u8, "let me help") } };
        content[1] = .{ .tool_call = .{
            .id = try gpa.dupe(u8, "tc1"),
            .name = try gpa.dupe(u8, "echo"),
            .arguments_json = try gpa.dupe(u8, "{\"msg\":\"hi\"}"),
        } };
        try transcript.append(.{
            .role = .assistant,
            .content = content,
            .timestamp = 1500,
            .stop_reason = .tool_use,
            .provider = try gpa.dupe(u8, "faux"),
            .model = try gpa.dupe(u8, "faux-1"),
            .api = try gpa.dupe(u8, "faux"),
            .usage = .{
                .input = 120,
                .output = 34,
                .cache_read = 10,
                .cache_write = 5,
                .cost_input = 0.0012,
                .cost_output = 0.0008,
                .cost_cache_read = 0.0001,
                .cost_cache_write = 0.0002,
            },
        });
    }
    // Second assistant message with whole-number costs to verify
    // that {d} -> .integer -> jsonF64 round-trip works.
    {
        const content = try gpa.alloc(ai.types.ContentBlock, 1);
        content[0] = .{ .text = .{ .text = try gpa.dupe(u8, "ok") } };
        try transcript.append(.{
            .role = .assistant,
            .content = content,
            .timestamp = 1600,
            .stop_reason = .stop,
            .usage = .{
                .input = 50,
                .output = 10,
                .cost_input = 1.0,
                .cost_output = 0.0,
            },
        });
    }

    const header = SessionHeader{
        .id = "01JXTEST",
        .created_at_ms = 1000,
        .updated_at_ms = 2000,
        .title = "test session",
        .provider = "faux",
        .model = "faux-1",
        .api = "faux",
        .thinking_level = "off",
    };

    try save(gpa, io, base, header, &transcript, null);

    var loaded = try load(gpa, io, base, "01JXTEST");
    defer loaded.deinit(gpa);

    try testing.expectEqualStrings("test session", loaded.header.title);
    try testing.expectEqualStrings("faux", loaded.header.provider);
    try testing.expectEqual(@as(usize, 3), loaded.transcript.messages.items.len);

    const m0 = loaded.transcript.messages.items[0];
    try testing.expectEqual(ai.types.Role.user, m0.role);
    try testing.expectEqualStrings("hi", m0.content[0].text.text);

    const m1 = loaded.transcript.messages.items[1];
    try testing.expectEqual(ai.types.Role.assistant, m1.role);
    try testing.expectEqual(@as(usize, 2), m1.content.len);
    try testing.expectEqualStrings("let me help", m1.content[0].text.text);
    try testing.expectEqualStrings("echo", m1.content[1].tool_call.name);
    try testing.expectEqual(ai.types.StopReason.tool_use, m1.stop_reason.?);
    // v1.31.0 — usage round-trips through disk.
    const u = m1.usage orelse return error.UsageMissing;
    try testing.expectEqual(@as(u64, 120), u.input);
    try testing.expectEqual(@as(u64, 34), u.output);
    try testing.expectEqual(@as(u64, 10), u.cache_read);
    try testing.expectEqual(@as(u64, 5), u.cache_write);
    try testing.expectEqual(@as(f64, 0.0012), u.cost_input.?);
    try testing.expectEqual(@as(f64, 0.0008), u.cost_output.?);
    try testing.expectEqual(@as(f64, 0.0001), u.cost_cache_read.?);
    try testing.expectEqual(@as(f64, 0.0002), u.cost_cache_write.?);
    // user message should have no usage.
    try testing.expect(m0.usage == null);
    // Second assistant message — whole-number cost round-trip.
    const m2 = loaded.transcript.messages.items[2];
    try testing.expectEqual(ai.types.Role.assistant, m2.role);
    const usage2 = m2.usage orelse return error.Usage2Missing;
    try testing.expectEqual(@as(u64, 50), usage2.input);
    try testing.expectEqual(@as(u64, 10), usage2.output);
    // 1.0 serializes as "1.0" and 0.0 as "0.0" — must survive round-trip.
    try testing.expectEqual(@as(f64, 1.0), usage2.cost_input.?);
    try testing.expectEqual(@as(f64, 0.0), usage2.cost_output.?);
    // No cache fields set — should be null/0.
    try testing.expectEqual(@as(u64, 0), usage2.cache_read);
    try testing.expect(usage2.cost_cache_read == null);
}

test "migrateSessionIfNeeded: v1 → current backs up + rewrites" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    const base = "/tmp/franky_mig_v1";
    _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, base);

    const v1_json =
        \\{"version":1,"id":"01J000","createdAtMs":100,"updatedAtMs":100,"title":"t","provider":"faux","model":"faux-1","api":"faux","thinkingLevel":"off"}
    ;
    const path = try std.fs.path.join(gpa, &.{ base, "session.json" });
    defer gpa.free(path);
    {
        var f = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, v1_json);
    }

    const r = try migrateSessionIfNeeded(gpa, io, base);
    try testing.expectEqual(@as(u32, 1), r.original_version);
    try testing.expectEqual(current_session_version, r.current_version);
    try testing.expect(r.migrated);

    const bak_path = try std.fmt.allocPrint(gpa, "{s}.bak", .{path});
    defer gpa.free(bak_path);
    const bak_bytes = try readWholeFile(gpa, io, bak_path);
    defer gpa.free(bak_bytes);
    try testing.expectEqualStrings(v1_json, bak_bytes);

    const new_bytes = try readWholeFile(gpa, io, path);
    defer gpa.free(new_bytes);
    const expected_version = try std.fmt.allocPrint(gpa, "\"version\": {d}", .{current_session_version});
    defer gpa.free(expected_version);
    try testing.expect(std.mem.indexOf(u8, new_bytes, expected_version) != null);
}

test "migrateSessionIfNeeded: same-version session is a no-op" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    const base = "/tmp/franky_mig_current";
    _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, base);

    const header: SessionHeader = .{
        .id = "01J001",
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .title = "t",
        .provider = "faux",
        .model = "faux-1",
        .api = "faux",
        .thinking_level = "off",
    };
    try writeSessionHeader(gpa, io, base, header);

    const r = try migrateSessionIfNeeded(gpa, io, base);
    try testing.expectEqual(current_session_version, r.original_version);
    try testing.expect(!r.migrated);

    const bak_path = try std.fs.path.join(gpa, &.{ base, "session.json.bak" });
    defer gpa.free(bak_path);
    const err = std.Io.Dir.cwd().openFile(io, bak_path, .{});
    try testing.expectError(error.FileNotFound, err);
}

test "migrateSessionIfNeeded: future version rejected" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    const base = "/tmp/franky_mig_future";
    _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, base);

    const future_json =
        \\{"version":999,"id":"01J999","createdAtMs":0,"updatedAtMs":0,"title":"t","provider":"faux","model":"faux-1","api":"faux","thinkingLevel":"off"}
    ;
    const path = try std.fs.path.join(gpa, &.{ base, "session.json" });
    defer gpa.free(path);
    {
        var f = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, future_json);
    }

    const err = migrateSessionIfNeeded(gpa, io, base);
    try testing.expectError(SessionMigrationError.UnsupportedSessionVersion, err);
}

test "sha256Hex produces 64-char lowercase hex" {
    const gpa = testing.allocator;
    const hex = try sha256Hex(gpa, "hello");
    defer gpa.free(hex);
    try testing.expectEqual(@as(usize, 64), hex.len);
    try testing.expectEqualStrings("2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824", hex);
}

// ─── v1.5.0 — $ref round-trip via object_store ────────────────────

test "transcript: small block stays inline; objects/ dir stays empty" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    const base = "/tmp/franky_refsmall";
    _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, base);

    var transcript = agent_mod.loop.Transcript.init(gpa);
    defer transcript.deinit();
    const content = try gpa.alloc(ai.types.ContentBlock, 1);
    content[0] = .{ .text = .{ .text = try gpa.dupe(u8, "hi") } };
    try transcript.append(.{ .role = .user, .content = content, .timestamp = 1 });

    const header = SessionHeader{
        .id = "01JXSMALL",
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .title = "s",
        .provider = "faux",
        .model = "faux-1",
        .api = "faux",
        .thinking_level = "off",
    };
    try save(gpa, io, base, header, &transcript, null);

    const t_path = try std.fmt.allocPrint(gpa, "{s}/01JXSMALL/transcript.jsonl", .{base});
    defer gpa.free(t_path);
    const t_bytes = try readWholeFile(gpa, io, t_path);
    defer gpa.free(t_bytes);
    try testing.expect(std.mem.indexOf(u8, t_bytes, "\"text\":\"hi\"") != null);
    try testing.expect(std.mem.indexOf(u8, t_bytes, "\"type\":\"ref\"") == null);

    const obj_path = try std.fmt.allocPrint(gpa, "{s}/01JXSMALL/objects", .{base});
    defer gpa.free(obj_path);
    if (std.Io.Dir.cwd().openDir(io, obj_path, .{ .iterate = true })) |*d_const| {
        var d = d_const.*;
        defer d.close(io);
        var it = d.iterate();
        const entry = try it.next(io);
        try testing.expect(entry == null);
    } else |_| {}
}

test "transcript: 32 KiB block externalized and round-trips through $ref" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    const base = "/tmp/franky_reflarge";
    _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, base);

    const big = try gpa.alloc(u8, object_store.inline_threshold_bytes + 100);
    defer gpa.free(big);
    @memset(big, 'z');

    var transcript = agent_mod.loop.Transcript.init(gpa);
    defer transcript.deinit();
    const content = try gpa.alloc(ai.types.ContentBlock, 1);
    content[0] = .{ .text = .{ .text = try gpa.dupe(u8, big) } };
    try transcript.append(.{ .role = .assistant, .content = content, .timestamp = 1 });

    const header = SessionHeader{
        .id = "01JXLARGE",
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .title = "s",
        .provider = "faux",
        .model = "faux-1",
        .api = "faux",
        .thinking_level = "off",
    };
    try save(gpa, io, base, header, &transcript, null);

    const t_path = try std.fmt.allocPrint(gpa, "{s}/01JXLARGE/transcript.jsonl", .{base});
    defer gpa.free(t_path);
    const t_bytes = try readWholeFile(gpa, io, t_path);
    defer gpa.free(t_bytes);
    try testing.expect(std.mem.indexOf(u8, t_bytes, "\"type\":\"ref\"") != null);
    try testing.expect(std.mem.indexOf(u8, t_bytes, "\"hash\":\"sha256:") != null);
    try testing.expect(t_bytes.len < big.len);

    var loaded = try load(gpa, io, base, "01JXLARGE");
    defer loaded.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), loaded.transcript.messages.items.len);
    const m = loaded.transcript.messages.items[0];
    try testing.expectEqual(@as(usize, 1), m.content.len);
    try testing.expectEqualSlices(u8, big, m.content[0].text.text);
}

test "transcript: missing blob during load surfaces a structured error" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    const base = "/tmp/franky_refmissing";
    _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, base);

    // Write a session first so the header is valid.
    var transcript = agent_mod.loop.Transcript.init(gpa);
    defer transcript.deinit();
    const big = try gpa.alloc(u8, object_store.inline_threshold_bytes + 100);
    defer gpa.free(big);
    @memset(big, 'x');
    {
        const content = try gpa.alloc(ai.types.ContentBlock, 1);
        content[0] = .{ .text = .{ .text = try gpa.dupe(u8, big) } };
        try transcript.append(.{ .role = .user, .content = content, .timestamp = 1 });
    }

    const header = SessionHeader{
        .id = "01JXMISS",
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .title = "s",
        .provider = "faux",
        .model = "faux-1",
        .api = "faux",
        .thinking_level = "off",
    };
    try save(gpa, io, base, header, &transcript, null);

    // Delete the objects dir so the ref cannot be resolved.
    const obj_path = try std.fmt.allocPrint(gpa, "{s}/01JXMISS/objects", .{base});
    defer gpa.free(obj_path);
    _ = std.Io.Dir.cwd().deleteTree(io, obj_path) catch {};

    const err = load(gpa, io, base, "01JXMISS");
    try testing.expectError(error.FileNotFound, err);
}

test "writeBranchTranscript + readBranchTranscript: round-trip preserves messages" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    const base = "/tmp/franky_br_rt";
    _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, base);

    var transcript = agent_mod.loop.Transcript.init(gpa);
    defer transcript.deinit();
    const c = try gpa.alloc(ai.types.ContentBlock, 1);
    c[0] = .{ .text = .{ .text = try gpa.dupe(u8, "branch test") } };
    try transcript.append(.{ .role = .user, .content = c, .timestamp = 1 });

    try writeBranchTranscript(gpa, io, base, &transcript, "experiment");

    // v1.30 — verify the snapshot is written as .jsonl with a meta header.
    const snap_path = try std.fmt.allocPrint(gpa, "{s}/transcripts/experiment.jsonl", .{base});
    defer gpa.free(snap_path);
    const snap_bytes = try readWholeFile(gpa, io, snap_path);
    defer gpa.free(snap_bytes);
    try testing.expect(std.mem.indexOf(u8, snap_bytes, "\"type\":\"meta\"") != null);

    var loaded = try readBranchTranscript(gpa, io, base, "experiment");
    defer loaded.deinit();
    try testing.expectEqual(@as(usize, 1), loaded.messages.items.len);
    try testing.expectEqualStrings("branch test", loaded.messages.items[0].content[0].text.text);
}

test "readBranchTranscript: missing snapshot yields FileNotFound" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    const base = "/tmp/franky_br_missing";
    _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, base);

    const err = readBranchTranscript(gpa, io, base, "nonexistent");
    try testing.expectError(error.FileNotFound, err);
}

test "writeBranchTranscript: large blocks still spill to shared objects/" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    const base = "/tmp/franky_br_spill";
    _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, base);

    var transcript = agent_mod.loop.Transcript.init(gpa);
    defer transcript.deinit();
    const big = try gpa.alloc(u8, object_store.inline_threshold_bytes + 200);
    defer gpa.free(big);
    @memset(big, 'z');
    {
        const content = try gpa.alloc(ai.types.ContentBlock, 1);
        content[0] = .{ .text = .{ .text = try gpa.dupe(u8, big) } };
        try transcript.append(.{ .role = .user, .content = content, .timestamp = 1 });
    }

    try writeBranchTranscript(gpa, io, base, &transcript, "big-branch");

    var loaded = try readBranchTranscript(gpa, io, base, "big-branch");
    defer loaded.deinit();
    try testing.expectEqual(@as(usize, 1), loaded.messages.items.len);
    try testing.expectEqualSlices(u8, big, loaded.messages.items[0].content[0].text.text);
}

test "transcript: threshold edge — just below stays inline, at threshold spills" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    const base = "/tmp/franky_tr_edge";
    _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, base);

    // --- Just below threshold (32 KiB - 100 bytes) stays inline ---
    {
        var transcript = agent_mod.loop.Transcript.init(gpa);
        defer transcript.deinit();
        const below_payload_len = object_store.inline_threshold_bytes - 100;
        const small = try gpa.alloc(u8, below_payload_len);
        defer gpa.free(small);
        @memset(small, 'a');
        {
            const content = try gpa.alloc(ai.types.ContentBlock, 1);
            content[0] = .{ .text = .{ .text = try gpa.dupe(u8, small) } };
            try transcript.append(.{ .role = .user, .content = content, .timestamp = 1 });
        }

        const header = SessionHeader{
            .id = "01JXEDGE1",
            .created_at_ms = 1,
            .updated_at_ms = 1,
            .title = "s",
            .provider = "faux",
            .model = "faux-1",
            .api = "faux",
            .thinking_level = "off",
        };
        try save(gpa, io, base, header, &transcript, null);

        var loaded = try load(gpa, io, base, "01JXEDGE1");
        defer loaded.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), loaded.transcript.messages.items.len);
        try testing.expectEqualSlices(u8, small, loaded.transcript.messages.items[0].content[0].text.text);

        const obj_path = try std.fmt.allocPrint(gpa, "{s}/01JXEDGE1/objects", .{base});
        defer gpa.free(obj_path);
        if (std.Io.Dir.cwd().openDir(io, obj_path, .{ .iterate = true })) |*d_const| {
            var d = d_const.*;
            defer d.close(io);
            var it = d.iterate();
            const entry = try it.next(io);
            try testing.expect(entry == null);
        } else |_| {}
    }

    // --- At threshold (32 KiB exactly) spills ---
    {
        var transcript = agent_mod.loop.Transcript.init(gpa);
        defer transcript.deinit();
        const at_payload_len = object_store.inline_threshold_bytes;
        const big = try gpa.alloc(u8, at_payload_len);
        defer gpa.free(big);
        @memset(big, 'b');
        {
            const content = try gpa.alloc(ai.types.ContentBlock, 1);
            content[0] = .{ .text = .{ .text = try gpa.dupe(u8, big) } };
            try transcript.append(.{ .role = .user, .content = content, .timestamp = 1 });
        }

        const header = SessionHeader{
            .id = "01JXEDGE2",
            .created_at_ms = 1,
            .updated_at_ms = 1,
            .title = "s",
            .provider = "faux",
            .model = "faux-1",
            .api = "faux",
            .thinking_level = "off",
        };
        try save(gpa, io, base, header, &transcript, null);

        var loaded = try load(gpa, io, base, "01JXEDGE2");
        defer loaded.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), loaded.transcript.messages.items.len);
        try testing.expectEqualSlices(u8, big, loaded.transcript.messages.items[0].content[0].text.text);
    }
}

test "Diagnostics round-trips through writeTranscript / readTranscript (v1.29.0)" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    const base = "/tmp/franky-session-diag";
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    var transcript = agent_mod.loop.Transcript.init(gpa);
    defer transcript.deinit();

    const c = try gpa.alloc(ai.types.ContentBlock, 1);
    c[0] = .{ .text = .{ .text = try gpa.dupe(u8, "ok") } };
    try transcript.append(.{
        .role = .assistant,
        .content = c,
        .timestamp = 100,
        .stop_reason = .stop,
        .diagnostics = .{
            .trace_id = try gpa.dupe(u8, "1777498943846-0007"),
            .finish_reason_raw = try gpa.dupe(u8, "STOP"),
            .parts_seen = 4,
            .candidates_tokens = 12,
            .thoughts_tokens = 561,
            .text_event_count = 3,
            .was_degenerate = false,
        },
    });

    const header: SessionHeader = .{
        .id = "01JDIAG",
        .created_at_ms = 0,
        .updated_at_ms = 0,
        .title = "diag",
        .provider = "google-gemini",
        .model = "gemini-2.5-pro",
        .api = "google-gemini",
        .thinking_level = "high",
    };
    try save(gpa, io, base, header, &transcript, null);

    var loaded = try load(gpa, io, base, "01JDIAG");
    defer loaded.deinit(gpa);

    try testing.expectEqual(@as(usize, 1), loaded.transcript.messages.items.len);
    const m = loaded.transcript.messages.items[0];
    try testing.expect(m.diagnostics != null);
    const d = m.diagnostics.?;
    try testing.expectEqualStrings("1777498943846-0007", d.trace_id.?);
    try testing.expectEqualStrings("STOP", d.finish_reason_raw.?);
    try testing.expectEqual(@as(u32, 4), d.parts_seen);
    try testing.expectEqual(@as(?u64, 12), d.candidates_tokens);
    try testing.expectEqual(@as(?u64, 561), d.thoughts_tokens);
    try testing.expectEqual(@as(u32, 3), d.text_event_count);
}

test "assertRefsInKeep: large content block hash is verified in keep list" {
    const gpa = testing.allocator;

    const payload_len = object_store.inline_threshold_bytes + 100;
    const big = try gpa.alloc(u8, payload_len);
    defer gpa.free(big);
    @memset(big, 'x');

    var transcript = agent_mod.loop.Transcript.init(gpa);
    defer transcript.deinit();
    const content = try gpa.alloc(ai.types.ContentBlock, 1);
    content[0] = .{ .text = .{ .text = try gpa.dupe(u8, big) } };
    try transcript.append(.{ .role = .user, .content = content, .timestamp = 1 });

    var tmp: std.ArrayList(u8) = .empty;
    defer tmp.deinit(gpa);
    appendContentBlockJson(&tmp, gpa, transcript.messages.items[0].content[0]) catch @panic("test: appendContentBlockJson failed");

    try testing.expect(tmp.items.len >= object_store.inline_threshold_bytes);

    const hex = try sha256Hex(gpa, tmp.items);
    defer gpa.free(hex);

    assertRefsInKeep(gpa, &transcript, &.{hex});
}

// ─── v1.30.0 JSONL format tests ───────────────────────────────────

/// Write a minimal `session.json` under `<base>/<id>/` so `load()`
/// can read the header. Returns the session_dir path (caller frees).
fn writeMinimalSessionHeader(allocator: std.mem.Allocator, io: std.Io, base: []const u8, id: []const u8) ![]u8 {
    const session_dir = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, id });
    try std.Io.Dir.cwd().createDirPath(io, session_dir);

    const session_json = try std.fmt.allocPrint(allocator, "{{\"version\":3,\"id\":\"{s}\",\"createdAtMs\":1,\"updatedAtMs\":1," ++
        "\"title\":\"t\",\"provider\":\"faux\",\"model\":\"faux-1\",\"api\":\"faux\"," ++
        "\"thinkingLevel\":\"off\",\"activeBranch\":\"main\",\"systemPromptHash\":\"\"}}", .{id});
    defer allocator.free(session_json);

    const session_path = try std.fmt.allocPrint(allocator, "{s}/session.json", .{session_dir});
    defer allocator.free(session_path);
    try atomicWrite(io, session_path, session_json);
    return session_dir;
}

test "v1.30: legacy .json transcript is read when .jsonl is absent" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    const base = "/tmp/franky_legacy_read";
    _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, base);

    const session_dir = try writeMinimalSessionHeader(gpa, io, base, "01JXLEG");
    defer gpa.free(session_dir);

    // Write a legacy single-JSON transcript.json (version 3 shape).
    const legacy_json =
        "{\"version\":3,\"branch\":\"main\",\"messages\":[" ++
        "{\"role\":\"user\",\"timestamp\":1000,\"content\":[{\"type\":\"text\",\"text\":\"legacy hello\"}]}" ++
        "]}";
    const legacy_path = try std.fmt.allocPrint(gpa, "{s}/transcript.json", .{session_dir});
    defer gpa.free(legacy_path);
    try atomicWrite(io, legacy_path, legacy_json);

    // readTranscript should find the .jsonl absent and fall back to .json.
    var loaded = try load(gpa, io, base, "01JXLEG");
    defer loaded.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), loaded.transcript.messages.items.len);
    try testing.expectEqualStrings("legacy hello", loaded.transcript.messages.items[0].content[0].text.text);
}

test "v1.30: empty JSONL (meta-only) yields zero messages" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    const base = "/tmp/franky_empty_jsonl";
    _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, base);

    const session_dir = try writeMinimalSessionHeader(gpa, io, base, "01JXEMPTY");
    defer gpa.free(session_dir);

    const jsonl_path = try std.fmt.allocPrint(gpa, "{s}/transcript.jsonl", .{session_dir});
    defer gpa.free(jsonl_path);
    try atomicWrite(io, jsonl_path, "{\"type\":\"meta\",\"version\":4,\"branch\":\"main\"}\n");

    var loaded = try load(gpa, io, base, "01JXEMPTY");
    defer loaded.deinit(gpa);
    try testing.expectEqual(@as(usize, 0), loaded.transcript.messages.items.len);
}

test "v1.30: truncated final line is skipped, prior messages load" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    const base = "/tmp/franky_truncated";
    _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, base);

    const session_dir = try writeMinimalSessionHeader(gpa, io, base, "01JXTRUNC");
    defer gpa.free(session_dir);

    // Meta header + one valid message + one truncated line.
    const jsonl_content =
        "{\"type\":\"meta\",\"version\":4,\"branch\":\"main\"}\n" ++
        "{\"role\":\"user\",\"timestamp\":1000,\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}\n" ++
        "{\"role\":\"assistant\",\"timestamp\":2000,\"content\":[{\"type\":\"text\",\"text\":\"trun";
    const jsonl_path = try std.fmt.allocPrint(gpa, "{s}/transcript.jsonl", .{session_dir});
    defer gpa.free(jsonl_path);
    try atomicWrite(io, jsonl_path, jsonl_content);

    var loaded = try load(gpa, io, base, "01JXTRUNC");
    defer loaded.deinit(gpa);
    // The valid user message loads; the truncated assistant line is skipped.
    try testing.expectEqual(@as(usize, 1), loaded.transcript.messages.items.len);
    try testing.expectEqualStrings("ok", loaded.transcript.messages.items[0].content[0].text.text);
}

test "v1.30: legacy .json branch snapshot is read when .jsonl is absent" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    const base = "/tmp/franky_br_legacy";
    _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer _ = std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, base);

    const snap_dir = try std.fmt.allocPrint(gpa, "{s}/transcripts", .{base});
    defer gpa.free(snap_dir);
    try std.Io.Dir.cwd().createDirPath(io, snap_dir);

    // Write a legacy single-JSON branch snapshot.
    const legacy_json =
        "{\"version\":3,\"branch\":\"old\",\"messages\":[" ++
        "{\"role\":\"user\",\"timestamp\":500,\"content\":[{\"type\":\"text\",\"text\":\"old branch\"}]}" ++
        "]}";
    const legacy_path = try std.fmt.allocPrint(gpa, "{s}/transcripts/old.json", .{base});
    defer gpa.free(legacy_path);
    try atomicWrite(io, legacy_path, legacy_json);

    var loaded = try readBranchTranscript(gpa, io, base, "old");
    defer loaded.deinit();
    try testing.expectEqual(@as(usize, 1), loaded.messages.items.len);
    try testing.expectEqualStrings("old branch", loaded.messages.items[0].content[0].text.text);
}

test "v1.32: cost-state line is appended and round-trips" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    const base = "/tmp/franky-session-coststate";
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    var transcript = agent_mod.loop.Transcript.init(gpa);
    defer transcript.deinit();

    // One assistant message with rich usage (tokens + cost + cache split).
    const c = try gpa.alloc(ai.types.ContentBlock, 1);
    c[0] = .{ .text = .{ .text = try gpa.dupe(u8, "ok") } };
    try transcript.append(.{
        .role = .assistant,
        .content = c,
        .timestamp = 100,
        .stop_reason = .stop,
        .provider = try gpa.dupe(u8, "anthropic"),
        .model = try gpa.dupe(u8, "claude-sonnet-5"),
        .api = try gpa.dupe(u8, "anthropic"),
        .usage = .{
            // input = total prompt tokens (30175 cached + 18 uncached = 30193).
            // Claude Code reports only the uncached portion (18) in
            // `input_tokens`; franky keeps the total here.
            .input = 30193,
            .output = 1069,
            .cache_read = 0,
            .cache_write = 30175,
            .thinking_tokens = 824,
            .cache_creation_ephemeral_5m = 30175,
            .cache_creation_ephemeral_1h = 0,
            .cost_input = 0.08,
            .cost_output = 0.0061315,
        },
    });

    var cost_state: ai.types.CostState = .{
        .total_api_duration_ms = 13121,
        .total_api_duration_without_retries_ms = 13069,
        .total_tool_duration_ms = 0,
        .total_lines_added = 0,
        .total_lines_removed = 0,
        .start_time_ms = 1793834435445,
        .started = true,
    };

    const header: SessionHeader = .{
        .id = "01JCOST",
        .created_at_ms = 1793834435445,
        .updated_at_ms = 1793834435445,
        .title = "cost",
        .provider = "anthropic",
        .model = "claude-sonnet-5",
        .api = "anthropic",
        .thinking_level = "high",
    };
    try save(gpa, io, base, header, &transcript, &cost_state);

    // Read the raw file and verify the cost-state line is present.
    const t_path = try std.fmt.allocPrint(gpa, "{s}/01JCOST/transcript.jsonl", .{base});
    defer gpa.free(t_path);
    const t_bytes = try readWholeFile(gpa, io, t_path);
    defer gpa.free(t_bytes);

    // The cost-state line must exist and carry the expected fields.
    try testing.expect(std.mem.indexOf(u8, t_bytes, "\"type\":\"cost-state\"") != null);
    try testing.expect(std.mem.indexOf(u8, t_bytes, "\"sessionId\":\"01JCOST\"") != null);
    try testing.expect(std.mem.indexOf(u8, t_bytes, "\"totalAPIDuration\":13121") != null);
    try testing.expect(std.mem.indexOf(u8, t_bytes, "\"totalAPIDurationWithoutRetries\":13069") != null);
    try testing.expect(std.mem.indexOf(u8, t_bytes, "\"startTime\":1793834435445") != null);
    try testing.expect(std.mem.indexOf(u8, t_bytes, "\"anthropic/claude-sonnet-5\":{") != null);
    try testing.expect(std.mem.indexOf(u8, t_bytes, "\"inputTokens\":18") != null);
    try testing.expect(std.mem.indexOf(u8, t_bytes, "\"outputTokens\":1069") != null);
    try testing.expect(std.mem.indexOf(u8, t_bytes, "\"thinkingTokens\":824") != null);
    try testing.expect(std.mem.indexOf(u8, t_bytes, "\"cacheCreationInputTokens\":30175") != null);
    try testing.expect(std.mem.indexOf(u8, t_bytes, "\"cacheCreationEphemeral5mInputTokens\":30175") != null);
    try testing.expect(std.mem.indexOf(u8, t_bytes, "\"hasUnknownModelCost\":false") != null);

    // Round-trip: readTranscript must skip the cost-state line (not
    // treat it as a message) AND restore the CostState accumulator.
    var loaded = try load(gpa, io, base, "01JCOST");
    defer loaded.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), loaded.transcript.messages.items.len);
    try testing.expectEqual(@as(u64, 30193), loaded.transcript.messages.items[0].usage.?.input);
    try testing.expectEqual(@as(u64, 824), loaded.transcript.messages.items[0].usage.?.thinking_tokens);
    try testing.expectEqual(@as(u64, 30175), loaded.transcript.messages.items[0].usage.?.cache_creation_ephemeral_5m);
    // v1.32.0 — CostState restored from the cost-state line.
    try testing.expect(loaded.transcript.cost_state != null);
    const rcs = loaded.transcript.cost_state.?;
    try testing.expectEqual(@as(u64, 13121), rcs.total_api_duration_ms);
    try testing.expectEqual(@as(u64, 13069), rcs.total_api_duration_without_retries_ms);
    try testing.expectEqual(@as(u64, 1793834435445), @as(u64, @intCast(rcs.start_time_ms)));
    try testing.expect(rcs.started);
}

test "v1.33: Claude-Code-compatible transcript v5 format" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    const base = "/tmp/franky_v5_compat";
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    var transcript = agent_mod.loop.Transcript.init(gpa);
    defer transcript.deinit();

    // User + assistant(tool_use) + tool_result — the 3-way conversation.
    {
        const c = try gpa.alloc(ai.types.ContentBlock, 1);
        c[0] = .{ .text = .{ .text = try gpa.dupe(u8, "hello") } };
        try transcript.append(.{ .role = .user, .content = c, .timestamp = 1795098929987 });
    }
    {
        const c = try gpa.alloc(ai.types.ContentBlock, 2);
        c[0] = .{ .text = .{ .text = try gpa.dupe(u8, "Let me check.") } };
        c[1] = .{ .tool_call = .{
            .id = try gpa.dupe(u8, "call_jJb4"),
            .name = try gpa.dupe(u8, "read"),
            .arguments_json = try gpa.dupe(u8, "{\"path\":\"/tmp\"}"),
        } };
        try transcript.append(.{
            .role = .assistant,
            .content = c,
            .timestamp = 1795098932185,
            .stop_reason = .tool_use,
            .provider = try gpa.dupe(u8, "openrouter"),
            .model = try gpa.dupe(u8, "openrouter/auto"),
            .api = try gpa.dupe(u8, "openai-chat"),
            .usage = .{ .input = 93824, .output = 25, .cache_read = 77516, .cache_write = 16290 },
        });
    }
    {
        const c = try gpa.alloc(ai.types.ContentBlock, 1);
        c[0] = .{ .text = .{ .text = try gpa.dupe(u8, "file contents") } };
        try transcript.append(.{
            .role = .tool_result,
            .content = c,
            .timestamp = 1795098932999,
            .tool_call_id = try gpa.dupe(u8, "call_jJb4"),
        });
    }

    const header: SessionHeader = .{
        .id = "01M7T3QT",
        .created_at_ms = 1795098929987,
        .updated_at_ms = 1795098932999,
        .title = "v5test",
        .provider = "openrouter",
        .model = "openrouter/auto",
        .api = "openai-chat",
        .thinking_level = "off",
    };
    var cost_state: ai.types.CostState = .{ .start_time_ms = 1795098929987, .started = true };
    try save(gpa, io, base, header, &transcript, &cost_state);

    // Raw format checks — verify the v5 on-disk SHAPE (not values, which the
    // round-trip below covers). Only check what the round-trip CAN'T:
    // record type, message wrapper, ISO timestamp, block/field names, version.
    const t_path = try std.fmt.allocPrint(gpa, "{s}/01M7T3QT/transcript.jsonl", .{base});
    defer gpa.free(t_path);
    const t_bytes = try readWholeFile(gpa, io, t_path);
    defer gpa.free(t_bytes);
    inline for ([_][]const u8{
        "{\"type\":\"meta\",\"version\":5",
        "{\"type\":\"user\"",
        "{\"type\":\"assistant\"",
        "\"message\":{\"role\":",
        "\"timestamp\":\"",
        "\"stop_reason\":\"tool_use\"",
        "\"type\":\"tool_use\"",
        "\"input\":{",
        "\"input_tokens\":",
        "\"output_tokens\":",
        "\"cache_read_input_tokens\":",
        "\"cache_creation_input_tokens\":",
        "\"type\":\"tool_result\"",
        "\"tool_use_id\":\"call_jJb4\"",
        "\"sessionId\":\"01M7T3QT\"",
    }) |needle| try testing.expect(std.mem.indexOf(u8, t_bytes, needle) != null);

    // Round-trip: structural assertions verify values survive write+read.
    var loaded = try load(gpa, io, base, "01M7T3QT");
    defer loaded.deinit(gpa);
    try testing.expectEqual(@as(usize, 3), loaded.transcript.messages.items.len);

    try testing.expectEqual(ai.types.Role.user, loaded.transcript.messages.items[0].role);
    try testing.expectEqualStrings("hello", loaded.transcript.messages.items[0].content[0].text.text);
    try testing.expectEqual(@as(i64, 1795098929987), loaded.transcript.messages.items[0].timestamp);

    const m1 = loaded.transcript.messages.items[1];
    try testing.expectEqual(ai.types.Role.assistant, m1.role);
    try testing.expectEqual(ai.types.StopReason.tool_use, m1.stop_reason.?);
    // usage.input restored to total (93824 = 18 uncached + 77516 cache_read + 16290 cache_write).
    try testing.expectEqual(@as(u64, 93824), m1.usage.?.input);
    try testing.expectEqual(@as(u64, 77516), m1.usage.?.cache_read);
    try testing.expectEqual(@as(u64, 16290), m1.usage.?.cache_write);
    try testing.expectEqualStrings("read", m1.content[1].tool_call.name);
    try testing.expectEqualStrings("call_jJb4", m1.content[1].tool_call.id);
    try testing.expectEqualStrings("openrouter", m1.provider.?);
    try testing.expectEqualStrings("openai-chat", m1.api.?);

    const m2 = loaded.transcript.messages.items[2];
    try testing.expectEqual(ai.types.Role.tool_result, m2.role);
    try testing.expectEqualStrings("call_jJb4", m2.tool_call_id.?);
    try testing.expectEqualStrings("file contents", m2.content[0].text.text);
}

test "v1.33: legacy v4 transcript still readable" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = testing.allocator;

    const base = "/tmp/franky_v4_legacy";
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, base);

    const session_dir = try std.fmt.allocPrint(gpa, "{s}/01LEGACY", .{base});
    defer gpa.free(session_dir);
    try std.Io.Dir.cwd().createDirPath(io, session_dir);

    // Write a v4-format transcript (no type field, top-level role,
    // epoch-ms timestamp, toolCall/arguments block).
    const v4_jsonl =
        "{\"type\":\"meta\",\"version\":4,\"branch\":\"main\"}\n" ++
        "{\"role\":\"user\",\"timestamp\":1000,\"content\":[{\"type\":\"text\",\"text\":\"old\"}]}\n" ++
        "{\"role\":\"assistant\",\"timestamp\":2000,\"stopReason\":\"toolUse\",\"content\":[{\"type\":\"toolCall\",\"id\":\"c1\",\"name\":\"read\",\"arguments\":{\"path\":\"/x\"}}]}\n" ++
        "{\"role\":\"toolResult\",\"timestamp\":3000,\"toolCallId\":\"c1\",\"content\":[{\"type\":\"text\",\"text\":\"result\"}]}\n";
    const t_path = try std.fmt.allocPrint(gpa, "{s}/transcript.jsonl", .{session_dir});
    defer gpa.free(t_path);
    try atomicWrite(io, t_path, v4_jsonl);

    // Write a minimal session.json so load() can read the header.
    const s_path = try std.fmt.allocPrint(gpa, "{s}/session.json", .{session_dir});
    defer gpa.free(s_path);
    try atomicWrite(io, s_path, "{\"version\":3,\"id\":\"01LEGACY\",\"createdAtMs\":0,\"updatedAtMs\":0,\"title\":\"\",\"provider\":\"\",\"model\":\"\",\"api\":\"\",\"thinkingLevel\":\"off\",\"activeBranch\":\"main\",\"systemPromptHash\":\"\"}\n");

    var loaded = try load(gpa, io, base, "01LEGACY");
    defer loaded.deinit(gpa);
    try testing.expectEqual(@as(usize, 3), loaded.transcript.messages.items.len);

    // v4 shapes: epoch-ms timestamp, toolCall block, stopReason:toolUse, role:toolResult.
    try testing.expectEqual(@as(i64, 1000), loaded.transcript.messages.items[0].timestamp);
    try testing.expectEqualStrings("old", loaded.transcript.messages.items[0].content[0].text.text);

    const m1 = loaded.transcript.messages.items[1];
    try testing.expectEqual(ai.types.Role.assistant, m1.role);
    try testing.expectEqual(ai.types.StopReason.tool_use, m1.stop_reason.?);
    try testing.expectEqualStrings("read", m1.content[0].tool_call.name);
    try testing.expectEqualStrings("c1", m1.content[0].tool_call.id);

    const m2 = loaded.transcript.messages.items[2];
    try testing.expectEqual(ai.types.Role.tool_result, m2.role);
    try testing.expectEqualStrings("c1", m2.tool_call_id.?);
    try testing.expectEqualStrings("result", m2.content[0].text.text);
}

fn incrementalTestHeader() SessionHeader {
    return .{
        .id = "incremental",
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .title = "before",
        .provider = "faux",
        .model = "faux-1",
        .api = "faux",
        .thinking_level = "off",
    };
}

fn incrementalTestAppend(transcript: *agent_mod.loop.Transcript, text: []const u8) !void {
    const allocator = transcript.allocator;
    const content = try allocator.alloc(ai.types.ContentBlock, 1);
    errdefer allocator.free(content);
    const owned_text = try allocator.dupe(u8, text);
    errdefer allocator.free(owned_text);
    content[0] = .{ .text = .{ .text = owned_text } };
    try transcript.append(.{ .role = .user, .content = content, .timestamp = 1000 });
}

test "incremental saves append messages and latest cost while updating header and blobs" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const allocator = testing.allocator;
    const base = "/tmp/franky_incremental_append";
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
    const path = base ++ "/incremental/transcript.jsonl";

    var writer = IncrementalSave.init(allocator, io);
    defer writer.deinit();
    var transcript = agent_mod.loop.Transcript.init(allocator);
    defer transcript.deinit();
    try incrementalTestAppend(&transcript, "first");
    var header = incrementalTestHeader();
    var cost: ai.types.CostState = .{ .total_api_duration_ms = 10 };
    try writer.save(base, header, &transcript, &cost, .checkpoint);
    const first = try readWholeFile(allocator, io, path);
    defer allocator.free(first);

    const large = try allocator.alloc(u8, object_store.inline_threshold_bytes + 100);
    defer allocator.free(large);
    @memset(large, 'z');
    try incrementalTestAppend(&transcript, large);
    header.title = "after";
    header.updated_at_ms = 42;
    cost.total_api_duration_ms = 99;
    try writer.save(base, header, &transcript, &cost, .checkpoint);
    const second = try readWholeFile(allocator, io, path);
    defer allocator.free(second);
    try testing.expect(std.mem.startsWith(u8, second, first));
    try testing.expect(std.mem.indexOf(u8, second[first.len..], "\"type\":\"ref\"") != null);
    try testing.expect(std.mem.indexOf(u8, second[first.len..], "\"type\":\"cost-state\"") != null);

    // An unchanged transcript with a new cost still appends an aggregate.
    cost.total_api_duration_ms = 123;
    try writer.save(base, header, &transcript, &cost, .checkpoint);
    const third = try readWholeFile(allocator, io, path);
    defer allocator.free(third);
    try testing.expect(std.mem.startsWith(u8, third, second));
    var loaded = try load(allocator, io, base, header.id);
    defer loaded.deinit(allocator);
    try testing.expectEqualStrings("after", loaded.header.title);
    try testing.expectEqual(@as(i64, 42), loaded.header.updated_at_ms);
    try testing.expectEqual(@as(usize, 2), loaded.transcript.messages.items.len);
    try testing.expectEqualStrings("first", loaded.transcript.messages.items[0].content[0].text.text);
    try testing.expectEqualSlices(u8, large, loaded.transcript.messages.items[1].content[0].text.text);
    try testing.expectEqual(@as(u64, 123), loaded.transcript.cost_state.?.total_api_duration_ms);

    // No messages and no cost produces no transcript bytes, but still
    // refreshes the header. A later null-cost message appends normally.
    header.title = "header only";
    try writer.save(base, header, &transcript, null, .messages);
    const unchanged = try readWholeFile(allocator, io, path);
    defer allocator.free(unchanged);
    try testing.expectEqualSlices(u8, third, unchanged);
    const header_only = try readSessionHeader(allocator, io, base ++ "/incremental");
    defer freeSessionHeader(allocator, header_only);
    try testing.expectEqualStrings("header only", header_only.title);
    try incrementalTestAppend(&transcript, "last");
    try writer.save(base, header, &transcript, null, .messages);
    const no_cost = try readWholeFile(allocator, io, path);
    defer allocator.free(no_cost);
    try testing.expect(std.mem.startsWith(u8, no_cost, third));
    try testing.expect(std.mem.indexOf(u8, no_cost[third.len..], "\"type\":\"cost-state\"") == null);
    var loaded_no_cost = try load(allocator, io, base, header.id);
    defer loaded_no_cost.deinit(allocator);
    try testing.expectEqual(@as(usize, 3), loaded_no_cost.transcript.messages.items.len);
    try testing.expectEqualStrings("last", loaded_no_cost.transcript.messages.items[2].content[0].text.text);
    try testing.expectEqual(@as(u64, 123), loaded_no_cost.transcript.cost_state.?.total_api_duration_ms);
}

test "incremental invalidation and truncation rewrite changed transcripts" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const allocator = testing.allocator;
    const base = "/tmp/franky_incremental_invalidate";
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
    const path = base ++ "/incremental/transcript.jsonl";
    var writer = IncrementalSave.init(allocator, io);
    defer writer.deinit();
    var transcript = agent_mod.loop.Transcript.init(allocator);
    defer transcript.deinit();
    try incrementalTestAppend(&transcript, "old");
    try incrementalTestAppend(&transcript, "tail");
    const header = incrementalTestHeader();
    try writer.save(base, header, &transcript, null, .messages);
    const original = try readWholeFile(allocator, io, path);
    defer allocator.free(original);

    const block = &transcript.messages.items[0].content[0].text;
    const replacement = try allocator.dupe(u8, "replacement");
    allocator.free(block.text);
    block.text = replacement;
    writer.invalidate();
    try writer.save(base, header, &transcript, null, .messages);
    const rewritten = try readWholeFile(allocator, io, path);
    defer allocator.free(rewritten);
    try testing.expect(!std.mem.startsWith(u8, rewritten, original));
    try testing.expect(std.mem.indexOf(u8, rewritten, "old") == null);
    try testing.expect(std.mem.indexOf(u8, rewritten, "replacement") != null);

    var removed = transcript.messages.pop().?;
    removed.deinit(allocator);
    try writer.save(base, header, &transcript, null, .messages);
    var loaded = try load(allocator, io, base, header.id);
    defer loaded.deinit(allocator);
    try testing.expectEqual(@as(usize, 1), loaded.transcript.messages.items.len);
    try testing.expectEqualStrings("replacement", loaded.transcript.messages.items[0].content[0].text.text);
    const truncated = try readWholeFile(allocator, io, path);
    defer allocator.free(truncated);
    try testing.expect(std.mem.indexOf(u8, truncated, "tail") == null);
}

test "incremental resume and cursor mismatch heal torn tails" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const allocator = testing.allocator;
    const base = "/tmp/franky_incremental_torn";
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
    const path = base ++ "/incremental/transcript.jsonl";
    var transcript = agent_mod.loop.Transcript.init(allocator);
    defer transcript.deinit();
    try incrementalTestAppend(&transcript, "kept");
    const header = incrementalTestHeader();
    var writer = IncrementalSave.init(allocator, io);
    defer writer.deinit();
    try writer.save(base, header, &transcript, null, .messages);

    // A corrupted tail with a different length forces a rewrite even for a
    // live writer. A fresh writer also rewrites unconditionally on resume.
    const original = try readWholeFile(allocator, io, path);
    defer allocator.free(original);
    const torn = try std.mem.concat(allocator, u8, &.{ original, "{torn" });
    defer allocator.free(torn);
    try atomicWrite(io, path, torn);
    try writer.save(base, header, &transcript, null, .messages);
    const healed = try readWholeFile(allocator, io, path);
    defer allocator.free(healed);
    try testing.expectEqualSlices(u8, original, healed);
    try atomicWrite(io, path, torn);
    // Resume from the reader's recovery of the intact records, rather than
    // assuming the in-memory transcript survived the interrupted process.
    var recovered_transcript = try readTranscript(allocator, io, base ++ "/incremental");
    defer recovered_transcript.deinit();
    try testing.expectEqual(@as(usize, 1), recovered_transcript.messages.items.len);
    var resumed = IncrementalSave.init(allocator, io);
    defer resumed.deinit();
    try resumed.save(base, header, &recovered_transcript, null, .messages);
    const resumed_bytes = try readWholeFile(allocator, io, path);
    defer allocator.free(resumed_bytes);
    try testing.expectEqualSlices(u8, original, resumed_bytes);
    // A missing transcript also forces a complete rewrite.
    try std.Io.Dir.cwd().deleteFile(io, path);
    try resumed.save(base, header, &transcript, null, .messages);
    const recreated = try readWholeFile(allocator, io, path);
    defer allocator.free(recreated);
    try testing.expectEqualSlices(u8, original, recreated);
    var loaded = try load(allocator, io, base, header.id);
    defer loaded.deinit(allocator);
    try testing.expectEqualStrings("kept", loaded.transcript.messages.items[0].content[0].text.text);
}

test "incremental failed append invalidates cursor before retry" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const allocator = testing.allocator;
    const base = "/tmp/franky_incremental_failure";
    const path = base ++ "/incremental/transcript.jsonl";
    const header_path = base ++ "/incremental/session.json";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, base) catch {};
    defer cwd.deleteTree(io, base) catch {};
    var transcript = agent_mod.loop.Transcript.init(allocator);
    defer transcript.deinit();
    try incrementalTestAppend(&transcript, "safe");
    const header = incrementalTestHeader();
    var writer = IncrementalSave.init(allocator, io);
    defer writer.deinit();
    try writer.save(base, header, &transcript, null, .messages);
    const bytes = try readWholeFile(allocator, io, path);
    defer allocator.free(bytes);

    // Make the header rename fail after the next message has been rendered
    // on the append path, before the transcript write is attempted.
    try incrementalTestAppend(&transcript, "after failure");
    try cwd.deleteFile(io, header_path);
    try cwd.createDirPath(io, header_path);
    if (writer.save(base, header, &transcript, null, .messages)) |_| {
        return error.TestUnexpectedResult;
    } else |_| {}
    try cwd.deleteTree(io, header_path);
    // Same-size corruption avoids triggering the separate length check: only
    // invalidation of the failed writer can make the retry rewrite this file.
    const corrupt = try allocator.dupe(u8, bytes);
    defer allocator.free(corrupt);
    @memset(corrupt, 'x');
    try atomicWrite(io, path, corrupt);
    try writer.save(base, header, &transcript, null, .messages);
    const recovered = try readWholeFile(allocator, io, path);
    defer allocator.free(recovered);
    try testing.expect(std.mem.startsWith(u8, recovered, bytes));
    var loaded = try load(allocator, io, base, header.id);
    defer loaded.deinit(allocator);
    try testing.expectEqual(@as(usize, 2), loaded.transcript.messages.items.len);
    try testing.expectEqualStrings("after failure", loaded.transcript.messages.items[1].content[0].text.text);
}

test "incremental identity and branch changes rewrite and own their keys" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const allocator = testing.allocator;
    const base = "/tmp/franky_incremental_identity";
    const other_base = "/tmp/franky_incremental_identity_other";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, base) catch {};
    cwd.deleteTree(io, other_base) catch {};
    defer cwd.deleteTree(io, base) catch {};
    defer cwd.deleteTree(io, other_base) catch {};
    var transcript = agent_mod.loop.Transcript.init(allocator);
    defer transcript.deinit();
    try incrementalTestAppend(&transcript, "one");
    var writer = IncrementalSave.init(allocator, io);
    defer writer.deinit();
    var header = incrementalTestHeader();
    var branch = [_]u8{ 'm', 'a', 'i', 'n' };
    header.active_branch = &branch;
    try writer.save(base, header, &transcript, null, .messages);
    // Mutating the borrowed key after save must not mutate the writer's key.
    @memcpy(&branch, "work");
    try writer.save(base, header, &transcript, null, .messages);
    const path = base ++ "/incremental/transcript.jsonl";
    const bytes = try readWholeFile(allocator, io, path);
    defer allocator.free(bytes);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"branch\":\"work\"") != null);
    var loaded = try load(allocator, io, base, header.id);
    defer loaded.deinit(allocator);
    try testing.expectEqualStrings("work", loaded.header.active_branch);
    try testing.expectEqual(@as(usize, 1), loaded.transcript.messages.items.len);

    // Preexisting sessions must be rewritten, not appended, on either an
    // id or parent-directory change (even if their byte lengths match).
    const second_dir = base ++ "/second";
    try cwd.createDirPath(io, second_dir);
    const stale = try allocator.dupe(u8, bytes);
    defer allocator.free(stale);
    @memset(stale, 'x');
    try atomicWrite(io, second_dir ++ "/transcript.jsonl", stale);
    header.id = "second";
    try writer.save(base, header, &transcript, null, .messages);
    var second = try load(allocator, io, base, header.id);
    defer second.deinit(allocator);
    try testing.expectEqual(@as(usize, 1), second.transcript.messages.items.len);
    try testing.expectEqualStrings("one", second.transcript.messages.items[0].content[0].text.text);

    header.id = "incremental";
    const second_bytes = try readWholeFile(allocator, io, second_dir ++ "/transcript.jsonl");
    defer allocator.free(second_bytes);
    const other_stale = try allocator.dupe(u8, second_bytes);
    defer allocator.free(other_stale);
    @memset(other_stale, 'x');
    const other_dir = other_base ++ "/incremental";
    try cwd.createDirPath(io, other_dir);
    try atomicWrite(io, other_dir ++ "/transcript.jsonl", other_stale);
    try writer.save(other_base, header, &transcript, null, .messages);
    var other = try load(allocator, io, other_base, header.id);
    defer other.deinit(allocator);
    try testing.expectEqual(@as(usize, 1), other.transcript.messages.items.len);
    try testing.expectEqualStrings("one", other.transcript.messages.items[0].content[0].text.text);
}

test "incremental first save migrates a legacy transcript" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const allocator = testing.allocator;
    const base = "/tmp/franky_incremental_legacy";
    const dir = base ++ "/incremental";
    const legacy_path = dir ++ "/transcript.json";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, base) catch {};
    defer cwd.deleteTree(io, base) catch {};
    try cwd.createDirPath(io, dir);
    try atomicWrite(io, legacy_path, "{\"version\":3,\"messages\":[{\"role\":\"user\",\"timestamp\":1000,\"content\":[{\"type\":\"text\",\"text\":\"legacy\"}]}]}");
    var transcript = try readTranscript(allocator, io, dir);
    defer transcript.deinit();
    var writer = IncrementalSave.init(allocator, io);
    defer writer.deinit();
    const header = incrementalTestHeader();
    try writer.save(base, header, &transcript, null, .messages);
    try testing.expectError(error.FileNotFound, cwd.openFile(io, legacy_path, .{}));
    try incrementalTestAppend(&transcript, "new");
    try writer.save(base, header, &transcript, null, .messages);
    var loaded = try load(allocator, io, base, header.id);
    defer loaded.deinit(allocator);
    try testing.expectEqual(@as(usize, 2), loaded.transcript.messages.items.len);
    try testing.expectEqualStrings("legacy", loaded.transcript.messages.items[0].content[0].text.text);
    try testing.expectEqualStrings("new", loaded.transcript.messages.items[1].content[0].text.text);
}

test "full and incremental saves keep tool inputs on one JSONL line" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const allocator = testing.allocator;
    const base = "/tmp/franky_incremental_tool_input";
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    var writer = IncrementalSave.init(allocator, io);
    defer writer.deinit();
    var transcript = agent_mod.loop.Transcript.init(allocator);
    defer transcript.deinit();
    const header = incrementalTestHeader();
    const inputs = [_][]const u8{ "{\n  \"text\": \"a\\nb\"\n}", "{\"broken\":" };
    const expected = [_][]const u8{ "{\"text\":\"a\\nb\"}", "{}" };
    for (0..2) |pass| {
        for (inputs) |input| {
            const content = try allocator.alloc(ai.types.ContentBlock, 1);
            errdefer allocator.free(content);
            const block: ai.types.ContentBlock = .{ .tool_call = .{ .id = "call", .name = "tool", .arguments_json = input } };
            content[0] = try block.dupe(allocator);
            errdefer content[0].deinit(allocator);
            try transcript.append(.{ .role = .assistant, .content = content, .timestamp = 1000 });
        }
        try writer.save(base, header, &transcript, null, .messages);
        var loaded = try load(allocator, io, base, header.id);
        defer loaded.deinit(allocator);
        try testing.expectEqual((pass + 1) * inputs.len, loaded.transcript.messages.items.len);
        for (loaded.transcript.messages.items, 0..) |message, i| {
            try testing.expectEqualStrings(expected[i % expected.len], message.content[0].tool_call.arguments_json);
        }
    }
}

test "incremental costs checkpoint every 20 turns and deduplicate final saves" {
    var threaded = test_h.threadedIo();
    defer threaded.deinit();
    const io = threaded.io();
    const allocator = testing.allocator;
    const base = "/tmp/franky_cost_checkpoints";
    const path = base ++ "/incremental/transcript.jsonl";
    const marker = "\"type\":\"cost-state\"";
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    var writer = IncrementalSave.init(allocator, io);
    defer writer.deinit();
    var transcript = agent_mod.loop.Transcript.init(allocator);
    defer transcript.deinit();
    const header = incrementalTestHeader();
    var cost: ai.types.CostState = .{ .started = true, .start_time_ms = 1 };

    for (1..41) |turn| {
        try incrementalTestAppend(&transcript, "turn");
        cost.total_api_duration_ms = @min(turn, 20);
        try writer.save(base, header, &transcript, &cost, .turn_complete);
        // Extra saves between turns shouldn't count toward the interval.
        try writer.save(base, header, &transcript, &cost, .messages);
        if (turn == 19 or turn == 20 or turn == 40) {
            const bytes = try readWholeFile(allocator, io, path);
            defer allocator.free(bytes);
            try testing.expectEqual(@as(usize, if (turn == 19) 0 else 1), std.mem.count(u8, bytes, marker));
        }
    }

    // New per-model usage alone is enough to write a final checkpoint,
    // even when API duration and dollar cost have not changed.
    const content = try allocator.alloc(ai.types.ContentBlock, 0);
    transcript.append(.{ .role = .assistant, .content = content, .timestamp = 1000, .usage = .{ .input = 7 } }) catch |err| {
        allocator.free(content);
        return err;
    };
    try writer.save(base, header, &transcript, &cost, .turn_complete);
    try writer.save(base, header, &transcript, &cost, .checkpoint);
    try writer.save(base, header, &transcript, &cost, .checkpoint);

    const bytes = try readWholeFile(allocator, io, path);
    defer allocator.free(bytes);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, bytes, marker));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\"inputTokens\":7"));
    var loaded = try load(allocator, io, base, header.id);
    defer loaded.deinit(allocator);
    try testing.expectEqual(@as(usize, 41), loaded.transcript.messages.items.len);
    try testing.expectEqual(@as(u64, 20), loaded.transcript.cost_state.?.total_api_duration_ms);
}
