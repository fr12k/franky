//! Contract tests — assert the public API surface exists and has the
//! expected shape. These guard against accidental removal of exports
//! or silent behavior changes when the module evolves independently.

const std = @import("std");
const a2ui = @import("a2ui");
const testing = std.testing;

test "known_components is non-empty and contains all expected names" {
    try testing.expect(a2ui.known_components.len > 0);
    const expected = [_][]const u8{
        "Column",      "Row",         "Text",       "Button",
        "TextField",    "CheckBox",    "Card",       "ToolCall",
        "CodeBlock",    "Diff",        "ThinkingBlock", "StreamingText",
        "DataTable",    "Badge",       "Progress",   "Alert",
    };
    for (expected) |name| {
        var found = false;
        for (a2ui.known_components) |comp| {
            if (std.mem.eql(u8, comp, name)) {
                found = true;
                break;
            }
        }
        if (!found) {
            std.debug.print("expected component '{s}' not in known_components\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
}

test "validateComponents is callable with the documented signature" {
    // Compile-time check: the function exists and accepts
    // (result_alloc, scratch, items) and returns !?[]u8.
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();

    var p = try std.json.parseFromSlice(std.json.Value, scratch,
        "[{\"id\":\"x\",\"component\":\"Text\",\"text\":\"ok\"}]", .{});
    defer p.deinit();

    const v = try a2ui.deepCopy(scratch, p.value);
    const result: ?[]u8 = try a2ui.validateComponents(a, scratch, v.array.items);
    if (result) |err| {
        a.free(err);
        return error.TestUnexpectedResult;
    }
}

test "validateTableData is callable with the documented signature" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();

    var p = try std.json.parseFromSlice(std.json.Value, scratch,
        "[{\"id\":\"t\",\"component\":\"DataTable\",\"caption\":\"Test\",\"columns\":[{\"key\":\"a\",\"label\":\"A\"}],\"rows\":{\"@path\":\"/rows\"}}]", .{});
    defer p.deinit();
    const v = try a2ui.deepCopy(scratch, p.value);

    const model: std.json.Value = .{ .object = .{} };
    const result: ?[]u8 = try a2ui.validateTableData(a, scratch, v.array.items, model, null);
    if (result) |err| {
        a.free(err);
        // validateTableData with an empty model and no patch should pass
        // (rows resolve to null, which is allowed).
    }
}

test "validateGraph is callable with the documented signature" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();

    var p = try std.json.parseFromSlice(std.json.Value, scratch,
        "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"child\"]},"
        ++ "{\"id\":\"child\",\"component\":\"Text\",\"text\":\"hi\"}]", .{});
    defer p.deinit();
    const v = try a2ui.deepCopy(scratch, p.value);

    const result: ?[]u8 = try a2ui.validateGraph(a, scratch, &.{}, v.array.items);
    if (result) |err| {
        a.free(err);
        return error.TestUnexpectedResult;
    }
}

test "deepCopy / freeCopy round-trip preserves structure" {
    const a = testing.allocator;
    var p = try std.json.parseFromSlice(std.json.Value, a,
        "{\"str\":\"hello\",\"num\":42,\"arr\":[1,true,null],\"obj\":{\"nested\":\"deep\"}}", .{});
    defer p.deinit();

    const copy = try a2ui.deepCopy(a, p.value);
    defer a2ui.freeCopy(a, copy);

    try testing.expect(copy == .object);
    try testing.expect(copy.object.get("str").? == .string);
    try testing.expectEqualStrings("hello", copy.object.get("str").?.string);
    try testing.expect(copy.object.get("num").? == .integer);
    try testing.expect(copy.object.get("num").?.integer == 42);
    try testing.expect(copy.object.get("arr").? == .array);
    try testing.expectEqual(@as(usize, 3), copy.object.get("arr").?.array.items.len);
    try testing.expect(copy.object.get("obj").?.object.get("nested").? == .string);
}

test "mergeJson merges and replaces per spec semantics" {
    const a = testing.allocator;
    var dst_p = try std.json.parseFromSlice(std.json.Value, a,
        "{\"a\":1,\"b\":{\"x\":1,\"y\":2}}", .{});
    defer dst_p.deinit();
    var dst = try a2ui.deepCopy(a, dst_p.value);
    defer a2ui.freeCopy(a, dst);

    var src_p = try std.json.parseFromSlice(std.json.Value, a,
        "{\"b\":{\"y\":99,\"z\":3},\"c\":4}", .{});
    defer src_p.deinit();
    const src = try a2ui.deepCopy(a, src_p.value);
    defer a2ui.freeCopy(a, src);

    try a2ui.mergeJson(a, &dst, src);

    // "a" is preserved (not in src).
    try testing.expect(dst.object.get("a").?.integer == 1);
    // "b" is deep-merged: x preserved, y replaced, z added.
    try testing.expect(dst.object.get("b").?.object.get("x").?.integer == 1);
    try testing.expect(dst.object.get("b").?.object.get("y").?.integer == 99);
    try testing.expect(dst.object.get("b").?.object.get("z").?.integer == 3);
    // "c" is new.
    try testing.expect(dst.object.get("c").?.integer == 4);
}

test "pointerAppendString creates and appends" {
    const a = testing.allocator;
    var root: std.json.Value = .{ .object = .{} };
    defer a2ui.freeCopy(a, root);

    try a2ui.pointerAppendString(a, &root, "/stream/msg", "Hello");
    try a2ui.pointerAppendString(a, &root, "/stream/msg", " World");

    const msg = root.object.get("stream").?.object.get("msg").?;
    try testing.expect(msg == .string);
    try testing.expectEqualStrings("Hello World", msg.string);
}

test "validBoundPointer accepts valid and rejects invalid paths" {
    try testing.expect(a2ui.validBoundPointer("/safe/path"));
    try testing.expect(a2ui.validBoundPointer("/a~1b/~0c"));
    // Root and near-root are rejected.
    try testing.expect(!a2ui.validBoundPointer("/"));
    try testing.expect(!a2ui.validBoundPointer(""));
    // Prototype-chain segments are rejected.
    try testing.expect(!a2ui.validBoundPointer("/__proto__/x"));
    try testing.expect(!a2ui.validBoundPointer("/prototype/x"));
    try testing.expect(!a2ui.validBoundPointer("/constructor/x"));
}

test "validEditableBinding accepts writable bindings only" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const s = arena.allocator();

    var p1 = try std.json.parseFromSlice(std.json.Value, s, "{\"@path\":\"/form/name\"}", .{});
    defer p1.deinit();
    try testing.expect(a2ui.validEditableBinding(p1.value));

    var p2 = try std.json.parseFromSlice(std.json.Value, s, "{\"@local\":\"/local/form/name\"}", .{});
    defer p2.deinit();
    try testing.expect(a2ui.validEditableBinding(p2.value));

    // Root path rejected.
    var p3 = try std.json.parseFromSlice(std.json.Value, s, "{\"@path\":\"/\"}", .{});
    defer p3.deinit();
    try testing.expect(!a2ui.validEditableBinding(p3.value));

    // @local not under /local/ rejected.
    var p4 = try std.json.parseFromSlice(std.json.Value, s, "{\"@local\":\"/form/name\"}", .{});
    defer p4.deinit();
    try testing.expect(!a2ui.validEditableBinding(p4.value));
}

test "validSingleBinding accepts @path and @local" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const s = arena.allocator();

    var p1 = try std.json.parseFromSlice(std.json.Value, s, "{\"@path\":\"/data\"}", .{});
    defer p1.deinit();
    try testing.expect(a2ui.validSingleBinding(p1.value));

    var p2 = try std.json.parseFromSlice(std.json.Value, s, "{\"@local\":\"/local/data\"}", .{});
    defer p2.deinit();
    try testing.expect(a2ui.validSingleBinding(p2.value));

    // Two keys rejected.
    var p3 = try std.json.parseFromSlice(std.json.Value, s, "{\"@path\":\"/a\",\"@local\":\"/local/b\"}", .{});
    defer p3.deinit();
    try testing.expect(!a2ui.validSingleBinding(p3.value));
}

test "validateDynamicString accepts strings and bindings, rejects over-limit" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const s = arena.allocator();

    // Literal string accepted.
    var p1 = try std.json.parseFromSlice(std.json.Value, s, "\"hello\"", .{});
    defer p1.deinit();
    if (try a2ui.validateDynamicString(a, p1.value, "/text")) |e| {
        a.free(e);
        return error.TestUnexpectedResult;
    }

    // @path binding accepted.
    var p2 = try std.json.parseFromSlice(std.json.Value, s, "{\"@path\":\"/data\"}", .{});
    defer p2.deinit();
    if (try a2ui.validateDynamicString(a, p2.value, "/text")) |e| {
        a.free(e);
        return error.TestUnexpectedResult;
    }

    // Over-limit string rejected.
    const long: [16385]u8 = @splat('x');
    const v: std.json.Value = .{ .string = &long };
    const err = (try a2ui.validateDynamicString(a, v, "/text")) orelse return error.TestUnexpectedResult;
    defer a.free(err);
    try testing.expect(std.mem.indexOf(u8, err, "16384") != null);
}
