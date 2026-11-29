//! DataTable-specific validation: shape, binding, and row/cell data checks.

const std = @import("std");
const limits = @import("limits.zig");
const validation = @import("validation.zig");

const validBoundPointer = validation.validBoundPointer;
const validTableString = validation.validTableString;
const validationError = validation.validationError;

pub fn validateTableShape(result_alloc: std.mem.Allocator, scratch: std.mem.Allocator, c: std.json.Value, prefix: []const u8) !?[]u8 {
    const caption = c.object.get("caption") orelse .null;
    if (!validTableString(caption, true))
        return validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/caption", .{prefix}), "DataTable requires a nonblank caption of at most 512 UTF-8 bytes");
    if (c.object.get("emptyText")) |v| if (!validTableString(v, false))
        return validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/emptyText", .{prefix}), "emptyText must be a string of at most 512 UTF-8 bytes");

    const rows = c.object.get("rows") orelse .null;
    const path = if (rows == .object) rows.object.get("@path") orelse .null else .null;
    if (rows != .object or rows.object.count() != 1 or path != .string or !validBoundPointer(path.string))
        return validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/rows", .{prefix}), "rows must be {\"@path\":\"/results/rows\"} with a valid non-root JSON pointer of at most 512 bytes");

    const columns = c.object.get("columns") orelse .null;
    if (columns != .array or columns.array.items.len == 0 or columns.array.items.len > limits.max_table_columns)
        return validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/columns", .{prefix}), "DataTable requires 1–12 columns");
    for (columns.array.items, 0..) |col, i| {
        const p = try std.fmt.allocPrint(scratch, "{s}/columns/{d}", .{ prefix, i });
        if (col != .object) return validationError(result_alloc, "VALIDATION_FAILED", p, "column must be an object");
        const key = col.object.get("key") orelse .null;
        const label = col.object.get("label") orelse .null;
        if (!validTableString(key, true) or !validTableString(label, true))
            return validationError(result_alloc, "VALIDATION_FAILED", p, "column requires nonblank key and label strings of at most 512 UTF-8 bytes each");
        for (columns.array.items[0..i]) |prev| {
            if (std.mem.eql(u8, key.string, prev.object.get("key").?.string))
                return validationError(result_alloc, "VALIDATION_FAILED", p, "duplicate column key");
        }
        if (col.object.get("align")) |alignment| {
            if (alignment != .string or !(std.mem.eql(u8, alignment.string, "start") or std.mem.eql(u8, alignment.string, "center") or std.mem.eql(u8, alignment.string, "end")))
                return validationError(result_alloc, "VALIDATION_FAILED", p, "column align must be start, center, or end");
        }
    }
    return null;
}

/// Only used with shape-validated components.
pub fn tableBinding(c: std.json.Value) ?[]const u8 {
    if (!std.mem.eql(u8, c.object.get("component").?.string, "DataTable")) return null;
    return c.object.get("rows").?.object.get("@path").?.string;
}

fn jsonChild(value: std.json.Value, key: []const u8) std.json.Value {
    switch (value) {
        .object => |obj| return obj.get(key) orelse .null,
        .array => |arr| {
            if (key.len == 0 or (key.len > 1 and key[0] == '0')) return .null;
            for (key) |ch| if (!std.ascii.isDigit(ch)) return .null;
            const i = std.fmt.parseInt(usize, key, 10) catch return .null;
            return if (i < arr.items.len) arr.items[i] else .null;
        },
        else => return .null,
    }
}

fn unescapeSegment(scratch: std.mem.Allocator, raw: []const u8) ![]u8 {
    // Unescape in place, then shrink so the caller frees the correct
    // length (safe allocators check the freed slice length against
    // the allocation size).
    const buf = try scratch.dupe(u8, raw);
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
    return try scratch.realloc(buf, w);
}

/// Read through the pending deep merge without copying or mutating the model.
pub fn tableRowsAfterMerge(scratch: std.mem.Allocator, model: std.json.Value, patch: ?std.json.Value, path: []const u8) !std.json.Value {
    var current = model;
    var incoming = patch;
    var segments = std.mem.splitScalar(u8, path[1..], '/');
    while (segments.next()) |raw| {
        const key = try unescapeSegment(scratch, raw);
        defer scratch.free(key);
        if (incoming) |value| {
            if (value == .object and current == .object) {
                incoming = value.object.get(key);
            } else {
                current = value;
                incoming = null;
            }
        }
        current = jsonChild(current, key);
    }
    return incoming orelse current;
}

/// Validate DataTable row/cell data against the existing + patched model.
pub fn validateTableData(result_alloc: std.mem.Allocator, scratch: std.mem.Allocator, items: []const std.json.Value, model: std.json.Value, patch: ?std.json.Value) !?[]u8 {
    for (items) |c| {
        const path = tableBinding(c) orelse continue;
        const rows = try tableRowsAfterMerge(scratch, model, patch, path);
        if (rows == .null) continue;
        if (rows != .array or rows.array.items.len > limits.max_table_rows)
            return validationError(result_alloc, "VALIDATION_FAILED", path, "DataTable rows must be null or an array of at most 100 objects");
        for (rows.array.items, 0..) |row, i| {
            if (row != .object)
                return validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/{d}", .{ path, i }), "DataTable row must be an object");
            for (c.object.get("columns").?.array.items) |col| {
                const key = col.object.get("key").?.string;
                const value = row.object.get(key) orelse continue;
                const valid = switch (value) {
                    .null, .bool, .integer => true,
                    .float => |n| std.math.isFinite(n),
                    .number_string => |n| blk: {
                        break :blk std.math.isFinite(std.fmt.parseFloat(f64, n) catch break :blk false);
                    },
                    .string => |s| s.len <= limits.max_table_text,
                    else => false,
                };
                if (!valid)
                    return validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/{d}", .{ path, i }), try std.fmt.allocPrint(scratch, "DataTable cell for key '{s}' must be null, a boolean, a finite number, or a string of at most 512 UTF-8 bytes", .{key}));
            }
        }
    }
    return null;
}
