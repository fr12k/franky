//! JSON utilities — deep copy, free, deep-merge, and pointer-append.

const std = @import("std");

/// Deep-copy a JSON value onto `allocator`.
pub fn deepCopy(allocator: std.mem.Allocator, v: std.json.Value) !std.json.Value {
    return switch (v) {
        .null, .bool, .integer, .float => v,
        .number_string => |s| .{ .number_string = try allocator.dupe(u8, s) },
        .string => |s| .{ .string = try allocator.dupe(u8, s) },
        .array => |arr| blk: {
            var out = try std.json.Array.initCapacity(allocator, arr.items.len);
            for (arr.items) |item| out.appendAssumeCapacity(try deepCopy(allocator, item));
            break :blk .{ .array = out };
        },
        .object => |obj| blk: {
            var out: std.json.ObjectMap = .{};
            try out.ensureTotalCapacity(allocator, obj.count());
            var it = obj.iterator();
            while (it.next()) |e| {
                out.putAssumeCapacity(try allocator.dupe(u8, e.key_ptr.*), try deepCopy(allocator, e.value_ptr.*));
            }
            break :blk .{ .object = out };
        },
    };
}

/// Free a deep-copied JSON value (mirrors `deepCopy` allocation).
pub fn freeCopy(allocator: std.mem.Allocator, v: std.json.Value) void {
    switch (v) {
        .null, .bool, .integer, .float => {},
        .string, .number_string => |s| allocator.free(s),
        .array => |arr| {
            var a = arr;
            for (a.items) |item| freeCopy(allocator, item);
            a.deinit();
        },
        .object => |obj| {
            var m = obj;
            var it = m.iterator();
            while (it.next()) |e| {
                allocator.free(e.key_ptr.*);
                freeCopy(allocator, e.value_ptr.*);
            }
            m.deinit(allocator);
        },
    }
}

/// Deep-merge `src` into `*dst` (spec updateDataModel semantics:
/// objects merge recursively, everything else replaces). `dst`
/// ownership stays with the caller; merged-in values are deep copies.
pub fn mergeJson(allocator: std.mem.Allocator, dst: *std.json.Value, src: std.json.Value) !void {
    if (dst.* == .object and src == .object) {
        var it = src.object.iterator();
        while (it.next()) |e| {
            const duped_key = try allocator.dupe(u8, e.key_ptr.*);
            const gop = try dst.object.getOrPut(allocator, duped_key);
            if (gop.found_existing) {
                allocator.free(duped_key);
                if (gop.value_ptr.* == .object and e.value_ptr.* == .object) {
                    try mergeJson(allocator, gop.value_ptr, e.value_ptr.*);
                } else {
                    freeCopy(allocator, gop.value_ptr.*);
                    gop.value_ptr.* = try deepCopy(allocator, e.value_ptr.*);
                }
            } else {
                gop.value_ptr.* = try deepCopy(allocator, e.value_ptr.*);
            }
        }
    } else {
        freeCopy(allocator, dst.*);
        dst.* = try deepCopy(allocator, src);
    }
}

/// Append `delta` to the string at RFC 6901 `path` inside `*root`,
/// creating intermediate objects and the leaf string as needed.
pub fn pointerAppendString(allocator: std.mem.Allocator, root: *std.json.Value, path: []const u8, delta: []const u8) !void {
    if (root.* != .object) {
        freeCopy(allocator, root.*);
        root.* = .{ .object = .{} };
    }
    var cur: *std.json.Value = root;
    var it = std.mem.splitScalar(u8, path[1..], '/');
    var last_seg: []const u8 = "";
    var segs: [64][]const u8 = undefined;
    var n: usize = 0;
    while (it.next()) |raw| {
        if (n >= segs.len) return error.PathTooDeep;
        segs[n] = raw;
        n += 1;
    }
    if (n == 0) return error.InvalidPath;
    last_seg = segs[n - 1];
    for (segs[0 .. n - 1]) |raw| {
        const seg = try unescapeSegment(allocator, raw);
        defer allocator.free(seg);
        if (cur.* != .object) return error.InvalidPath;
        const duped = try allocator.dupe(u8, seg);
        const gop = try cur.object.getOrPut(allocator, duped);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .object = .{} };
        } else {
            allocator.free(duped);
            if (gop.value_ptr.* != .object) return error.InvalidPath;
        }
        cur = gop.value_ptr;
    }
    const seg = try unescapeSegment(allocator, last_seg);
    defer allocator.free(seg);
    if (cur.* != .object) return error.InvalidPath;
    const duped_key = try allocator.dupe(u8, seg);
    const gop = try cur.object.getOrPut(allocator, duped_key);
    if (gop.found_existing) {
        allocator.free(duped_key);
        if (gop.value_ptr.* != .string) return error.TypeMismatch;
        const joined = try std.fmt.allocPrint(allocator, "{s}{s}", .{ gop.value_ptr.string, delta });
        allocator.free(gop.value_ptr.string);
        gop.value_ptr.* = .{ .string = joined };
    } else {
        gop.value_ptr.* = .{ .string = try allocator.dupe(u8, delta) };
    }
}

fn unescapeSegment(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const buf = try allocator.dupe(u8, raw);
    var i: usize = 0;
    var w: usize = 0;
    while (i < buf.len) : (i += 1) {
        if (buf[i] == '~' and i + 1 < buf.len) {
            if (buf[i + 1] == '0') {
                buf[w] = '~';
                i += 1;
            } else if (buf[i + 1] == '1') {
                buf[w] = '/';
                i += 1;
            } else {
                buf[w] = buf[i];
            }
        } else {
            buf[w] = buf[i];
        }
        w += 1;
    }
    if (w == buf.len) return buf;
    return try allocator.realloc(buf, w);
}
