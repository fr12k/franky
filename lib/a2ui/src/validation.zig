//! Binding and pointer validation — pure functions, no side effects.

const std = @import("std");
const limits = @import("limits.zig");

/// A binding object must contain exactly one key, "@path" or "@local",
/// whose value is a valid non-root JSON pointer.
pub fn validSingleBinding(v: std.json.Value) bool {
    if (v != .object or v.object.count() != 1) return false;
    const obj = v.object;
    if (obj.get("@path")) |p| return p == .string and validBoundPointer(p.string);
    if (obj.get("@local")) |p| return p == .string and
        std.mem.startsWith(u8, p.string, "/local/") and validBoundPointer(p.string);
    return false;
}

/// Editable form bindings must be single-key @path or @local pointers
/// that can be written by the client.
pub fn validEditableBinding(v: std.json.Value) bool {
    if (v != .object or v.object.count() != 1) return false;
    const obj = v.object;
    const local = obj.get("@local");
    if (local) |p| return p == .string and
        std.mem.startsWith(u8, p.string, "/local/") and validBoundPointer(p.string);
    const path = obj.get("@path") orelse return false;
    return path == .string and validBoundPointer(path.string);
}

/// Validate a JSON pointer (RFC 6901): must start with '/', be non-root,
/// use valid ~0/~1 escapes, and not contain prototype-chain segments.
pub fn validBoundPointer(path: []const u8) bool {
    if (path.len < 2 or path.len > limits.max_binding_path or path[0] != '/') return false;
    var i: usize = 1;
    while (i <= path.len) {
        const start = i;
        while (i < path.len and path[i] != '/') : (i += 1) {
            if (path[i] == '~') {
                i += 1;
                if (i == path.len or (path[i] != '0' and path[i] != '1')) return false;
            }
        }
        const segment = path[start..i];
        if (std.mem.eql(u8, segment, "__proto__") or
            std.mem.eql(u8, segment, "prototype") or
            std.mem.eql(u8, segment, "constructor")) return false;
        if (i == path.len) break;
        i += 1;
    }
    return true;
}

/// Validate a dynamic string: a literal string (up to max_dynamic_string bytes)
/// or a single-key @path/@local binding. Returns an allocated error message
/// on failure, null on success.
pub fn validateDynamicString(result_alloc: std.mem.Allocator, v: std.json.Value, path: []const u8) !?[]u8 {
    switch (v) {
        .string => |s| {
            if (s.len > limits.max_dynamic_string)
                return try validationError(result_alloc, "VALIDATION_FAILED", path, "string value exceeds 16384 byte limit");
            return null;
        },
        .object => {
            if (v.object.get("@call") != null)
                return try validationError(result_alloc, "EXPRESSION_ERROR", path, "@call function bindings are not supported in the PoC");
            if (v.object.count() != 1)
                return try validationError(result_alloc, "VALIDATION_FAILED", path, "dynamic value binding must contain exactly one source");
            const p = v.object.get("@path") orelse v.object.get("@local") orelse
                return try validationError(result_alloc, "VALIDATION_FAILED", path, "dynamic value must be a string or a single @path/@local binding");
            if (v.object.count() != 1 or p != .string)
                return try validationError(result_alloc, "VALIDATION_FAILED", path, "dynamic binding must contain one source and a JSON-pointer string");
            if (v.object.get("@local") != null and !std.mem.startsWith(u8, p.string, "/local/"))
                return try validationError(result_alloc, "VALIDATION_FAILED", path, "@local paths must be under /local/");
            if (!validBoundPointer(p.string))
                return try validationError(result_alloc, "VALIDATION_FAILED", path, "dynamic binding path must be a valid non-root JSON pointer");
            return null;
        },
        else => return try validationError(result_alloc, "VALIDATION_FAILED", path, "expected stringOrPath (string or {\"@path\": ...})"),
    }
}

pub fn validTableString(v: std.json.Value, nonblank: bool) bool {
    return v == .string and v.string.len <= limits.max_table_text and
        (!nonblank or std.mem.trim(u8, v.string, " \t\r\n").len > 0);
}

pub fn validationError(result_alloc: std.mem.Allocator, code: []const u8, path: []const u8, message: []const u8) !?[]u8 {
    const ErrPayload = struct {
        code: []const u8,
        path: []const u8,
        message: []const u8,
    };
    const Wrap = struct { @"error": ErrPayload };
    return try std.json.Stringify.valueAlloc(result_alloc, Wrap{ .@"error" = .{
        .code = code,
        .path = path,
        .message = message,
    } }, .{});
}
