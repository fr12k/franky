//! Validation tests for the a2ui module — tests the public API directly.

const std = @import("std");
const a2ui = @import("a2ui");
const testing = std.testing;

fn parse(a: std.mem.Allocator, s: []const u8) !std.json.Value {
    var p = try std.json.parseFromSlice(std.json.Value, a, s, .{});
    defer p.deinit();
    return try a2ui.deepCopy(a, p.value);
}

fn freeVal(a: std.mem.Allocator, v: std.json.Value) void {
    a2ui.freeCopy(a, v);
}

fn expectOk(result: std.mem.Allocator, scratch: std.mem.Allocator, json: []const u8) !void {
    const v = try parse(scratch, json);
    const items = v.array.items;
    if (try a2ui.validateComponents(result, scratch, items)) |e| {
        result.free(e);
        return error.TestUnexpectedResult;
    }
}

fn expectErr(result: std.mem.Allocator, scratch: std.mem.Allocator, json: []const u8, expect_substr: []const u8) !void {
    const v = try parse(scratch, json);
    const items = v.array.items;
    const err = (try a2ui.validateComponents(result, scratch, items)) orelse {
        std.debug.print("expected error containing '{s}' but validation passed\n", .{expect_substr});
        return error.TestUnexpectedResult;
    };
    defer result.free(err);
    if (std.mem.indexOf(u8, err, expect_substr) == null) {
        std.debug.print("error '{s}' does not contain '{s}'\n", .{ err, expect_substr });
        return error.TestUnexpectedResult;
    }
}

test "validateComponents accepts a valid surface" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try expectOk(testing.allocator, arena.allocator(),
        \\[{"id":"root","component":"Column","children":["t"]},
        \\{"id":"t","component":"Text","text":"hello"}]
    );
}

test "validateComponents rejects unknown component" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try expectErr(testing.allocator, arena.allocator(),
        \\[{"id":"x","component":"MadeUp"}]
    , "unknown component");
}

test "validateComponents rejects duplicate ids" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try expectErr(testing.allocator, arena.allocator(),
        \\[{"id":"x","component":"Text","text":"a"},
        \\{"id":"x","component":"Text","text":"b"}]
    , "duplicate component id");
}

test "validateComponents rejects missing id" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try expectErr(testing.allocator, arena.allocator(),
        \\[{"component":"Text","text":"a"}]
    , "component missing");
}

test "validBoundPointer rejects root and unsafe segments" {
    try testing.expect(!a2ui.validBoundPointer("/"));
    try testing.expect(!a2ui.validBoundPointer(""));
    try testing.expect(!a2ui.validBoundPointer("/__proto__/x"));
    try testing.expect(!a2ui.validBoundPointer("/constructor/x"));
    try testing.expect(a2ui.validBoundPointer("/safe/path"));
    try testing.expect(a2ui.validBoundPointer("/a~1b/~0c"));
}

test "validEditableBinding accepts @path and /local/ @local" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p1 = try parse(a, "{\"@path\":\"/form/name\"}");
    try testing.expect(a2ui.validEditableBinding(p1));

    const p2 = try parse(a, "{\"@local\":\"/local/form/name\"}");
    try testing.expect(a2ui.validEditableBinding(p2));
}

test "validEditableBinding rejects root and non-local @local" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p1 = try parse(a, "{\"@path\":\"/\"}");
    try testing.expect(!a2ui.validEditableBinding(p1));

    const p2 = try parse(a, "{\"@local\":\"/form/name\"}");
    try testing.expect(!a2ui.validEditableBinding(p2));
}

test "validateDynamicString rejects over-limit strings" {
    const long: [16385]u8 = @splat('x');
    const v: std.json.Value = .{ .string = &long };
    const err = (try a2ui.validateDynamicString(testing.allocator, v, "/text")) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(err);
    try testing.expect(std.mem.indexOf(u8, err, "16384 byte limit") != null);
}

test "Alert validates literal and bound text and the closed tone enum" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectOk(testing.allocator, a,
        \\[{"id":"msg","component":"Alert","text":"Build failed","tone":"error"}]
    );
    try expectOk(testing.allocator, a,
        \\[{"id":"msg","component":"Alert","text":{"@path":"/status/message"}}]
    );
    try expectErr(testing.allocator, a,
        \\[{"id":"msg","component":"Alert"}]
    , "/text");
    try expectErr(testing.allocator, a,
        \\[{"id":"msg","component":"Alert","text":"ok","tone":"neutral"}]
    , "/tone");
}

test "deepCopy and freeCopy round-trip" {
    const a = testing.allocator;
    const v = try parse(a, "{\"a\":[1,\"two\",true,null],\"b\":{}}");
    defer freeVal(a, v);
    const copy = try a2ui.deepCopy(a, v);
    defer freeVal(a, copy);
    try testing.expect(copy == .object);
    try testing.expect(copy.object.get("a").? == .array);
    try testing.expect(copy.object.get("a").?.array.items.len == 4);
}

test "mergeJson deep-merges objects" {
    const a = testing.allocator;
    var dst = try parse(a, "{\"a\":1,\"b\":{\"x\":1}}");
    defer freeVal(a, dst);
    const src = try parse(a, "{\"b\":{\"y\":2},\"c\":3}");
    defer freeVal(a, src);
    try a2ui.mergeJson(a, &dst, src);
    try testing.expect(dst.object.get("a").?.integer == 1);
    try testing.expect(dst.object.get("b").?.object.get("x").?.integer == 1);
    try testing.expect(dst.object.get("b").?.object.get("y").?.integer == 2);
    try testing.expect(dst.object.get("c").?.integer == 3);
}

test "known_components includes Alert" {
    var found_alert = false;
    for (a2ui.known_components) |comp| {
        if (std.mem.eql(u8, comp, "Alert")) found_alert = true;
    }
    try testing.expect(found_alert);
}
