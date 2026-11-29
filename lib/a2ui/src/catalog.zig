//! Component catalog — known component names and the main batch validator.
//!
//! Pure validation: takes an allocator and JSON component array, returns
//! an allocated error string on failure or null on success. No side effects.

const std = @import("std");
const limits = @import("limits.zig");
const validation = @import("validation.zig");
const table = @import("table.zig");

const validateDynamicString = validation.validateDynamicString;
const validSingleBinding = validation.validSingleBinding;
const validEditableBinding = validation.validEditableBinding;
const validBoundPointer = validation.validBoundPointer;
const validationError = validation.validationError;

pub const known_components = [_][]const u8{
    "Column", "Row", "Text", "Button", "TextField", "CheckBox",
    "Card", "ToolCall", "CodeBlock", "Diff", "ThinkingBlock",
    "StreamingText", "DataTable", "Badge", "Progress", "Alert",
};

fn isKnownComponent(name: []const u8) bool {
    for (known_components) |k| if (std.mem.eql(u8, k, name)) return true;
    return false;
}

/// Validate a component batch (adjacency list). Returns an allocated
/// error string on failure, null on success. Caller frees the error string
/// with `result_alloc`. Temporary allocations use `scratch` (an arena
/// the caller creates and frees).
pub fn validateComponents(result_alloc: std.mem.Allocator, scratch: std.mem.Allocator, items: []const std.json.Value) !?[]u8 {
    if (items.len > limits.max_components)
        return validationError(result_alloc, "VALIDATION_FAILED", "/components", "surface exceeds 512 components");
    var ids = std.StringHashMap(void).init(scratch);
    defer ids.deinit();

    // Pass 1: shape + id collection.
    for (items, 0..) |c, i| {
        const path_prefix = try std.fmt.allocPrint(scratch, "/components/{d}", .{i});
        if (c != .object)
            return try validationError(result_alloc, "VALIDATION_FAILED", path_prefix, "component must be an object");
        const id_v = c.object.get("id") orelse
            return try validationError(result_alloc, "VALIDATION_FAILED", path_prefix, "component missing \"id\"");
        if (id_v != .string or id_v.string.len == 0)
            return try validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/id", .{path_prefix}), "id must be a non-empty string");
        const gop = try ids.getOrPut(id_v.string);
        if (gop.found_existing)
            return try validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/id", .{path_prefix}), "duplicate component id");
        const comp_v = c.object.get("component") orelse
            return try validationError(result_alloc, "VALIDATION_FAILED", path_prefix, "component missing \"component\" type");
        if (comp_v != .string)
            return try validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/component", .{path_prefix}), "component type must be a string");
        if (!isKnownComponent(comp_v.string))
            return try validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/component", .{path_prefix}), try std.fmt.allocPrint(scratch, "unknown component \"{s}\" — catalog: {s}", .{ comp_v.string, try std.mem.join(scratch, ", ", &known_components) }));
    }

    // Pass 2: structural references + per-type prop validation.
    for (items, 0..) |c, i| {
        const path_prefix = try std.fmt.allocPrint(scratch, "/components/{d}", .{i});
        const comp = c.object.get("component").?.string;

        if (c.object.get("visible")) |visible| {
            switch (visible) {
                .bool => {},
                .object => if (!validSingleBinding(visible))
                    return try validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/visible", .{path_prefix}), "visible must be a boolean or a single @path/@local JSON pointer binding"),
                else => return try validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/visible", .{path_prefix}), "visible must be a boolean or a single @path/@local JSON pointer binding"),
            }
        }

        if (c.object.get("children")) |ch| {
            if (ch != .array)
                return try validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/children", .{path_prefix}), "children must be an array of component ids (template ChildLists are not supported)");
            for (ch.array.items, 0..) |kid, k| {
                if (kid != .string)
                    return try validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/children/{d}", .{ path_prefix, k }), "child reference must be a component id string");
            }
        }
        if (c.object.get("child")) |ch| {
            if (ch != .string)
                return try validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/child", .{path_prefix}), "child must be a component id string");
        }

        if (std.mem.eql(u8, comp, "Text")) {
            const t = c.object.get("text") orelse
                return try validationError(result_alloc, "VALIDATION_FAILED", path_prefix, "Text component requires \"text\"");
            if (try validateDynamicString(result_alloc, t, try std.fmt.allocPrint(scratch, "{s}/text", .{path_prefix}))) |e| return e;
        } else if (std.mem.eql(u8, comp, "Button")) {
            const t = c.object.get("label") orelse
                return try validationError(result_alloc, "VALIDATION_FAILED", path_prefix, "Button component requires \"label\"");
            if (try validateDynamicString(result_alloc, t, try std.fmt.allocPrint(scratch, "{s}/label", .{path_prefix}))) |e| return e;
            if (c.object.get("action")) |act| {
                if (act != .object)
                    return try validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/action", .{path_prefix}), "action must be an object");
                const ev_opt = act.object.get("event");
                const local_opt = act.object.get("local");
                if ((ev_opt == null) == (local_opt == null) or act.object.count() != 1)
                    return try validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/action", .{path_prefix}), "action must contain exactly one of event or local");
                if (local_opt) |local| {
                    if (try validateLocalAction(result_alloc, scratch, local, try std.fmt.allocPrint(scratch, "{s}/action/local", .{path_prefix}))) |e| return e;
                } else if (ev_opt) |ev| {
                    if (ev != .object)
                        return try validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/action/event", .{path_prefix}), "action.event must be an object");
                    const name = ev.object.get("name") orelse
                        return try validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/action/event/name", .{path_prefix}), "action.event requires \"name\"");
                    if (name != .string or name.string.len == 0)
                        return try validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/action/event/name", .{path_prefix}), "action.event.name must be a non-empty string");
                    if (ev.object.get("userMessage")) |um| {
                        if (um != .string)
                            return try validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/action/event/userMessage", .{path_prefix}), "action.event.userMessage must be a string");
                    }
                    if (ev.object.get("context")) |ctx| {
                        if (ctx != .object)
                            return try validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/action/event/context", .{path_prefix}), "action.event.context must be an object of literal values or single-key {\"@path\": \"/...\"} bindings");
                        var ctx_it = ctx.object.iterator();
                        while (ctx_it.next()) |entry| {
                            const cv = entry.value_ptr.*;
                            if (cv == .object and cv.object.get("@path") != null and !validSingleBinding(cv))
                                return try validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/action/event/context", .{path_prefix}), "context binding must be a single-key {\"@path\": \"/...\"} with a valid non-root JSON pointer of at most 512 bytes");
                        }
                    }
                }
            }
        } else if (std.mem.eql(u8, comp, "TextField")) {
            const l = c.object.get("label") orelse
                return try validationError(result_alloc, "VALIDATION_FAILED", path_prefix, "TextField component requires \"label\"");
            if (try validateDynamicString(result_alloc, l, try std.fmt.allocPrint(scratch, "{s}/label", .{path_prefix}))) |e| return e;
            const v = c.object.get("value") orelse
                return try validationError(result_alloc, "VALIDATION_FAILED", path_prefix, "TextField component requires \"value\" ({\"@path\": \"/...\"} two-way binding)");
            if (!validEditableBinding(v))
                return try validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/value", .{path_prefix}), "TextField.value must be a single-key @path or @local binding with a writable non-root JSON pointer of at most 512 bytes");
        } else if (std.mem.eql(u8, comp, "CheckBox")) {
            const l = c.object.get("label") orelse
                return try validationError(result_alloc, "VALIDATION_FAILED", path_prefix, "CheckBox component requires \"label\"");
            if (try validateDynamicString(result_alloc, l, try std.fmt.allocPrint(scratch, "{s}/label", .{path_prefix}))) |e| return e;
            const v = c.object.get("checked") orelse
                return try validationError(result_alloc, "VALIDATION_FAILED", path_prefix, "CheckBox component requires \"checked\" (boolean or {\"@path\": \"/...\"} two-way binding)");
            switch (v) {
                .bool => {},
                .object => {
                    if (!validEditableBinding(v))
                        return try validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/checked", .{path_prefix}), "CheckBox.checked must be a single-key @path or @local binding with a writable non-root JSON pointer (@call is not supported)");
                },
                else => return try validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/checked", .{path_prefix}), "CheckBox.checked must be a boolean or a {\"@path\": \"/...\"} binding"),
            }
        } else if (std.mem.eql(u8, comp, "Card")) {
            if (c.object.get("title")) |t|
                if (try validateDynamicString(result_alloc, t, try std.fmt.allocPrint(scratch, "{s}/title", .{path_prefix}))) |e| return e;
            if (c.object.get("subtitle")) |t|
                if (try validateDynamicString(result_alloc, t, try std.fmt.allocPrint(scratch, "{s}/subtitle", .{path_prefix}))) |e| return e;
        } else if (std.mem.eql(u8, comp, "ToolCall")) {
            const n = c.object.get("name") orelse
                return try validationError(result_alloc, "VALIDATION_FAILED", path_prefix, "ToolCall component requires \"name\"");
            if (try validateDynamicString(result_alloc, n, try std.fmt.allocPrint(scratch, "{s}/name", .{path_prefix}))) |e| return e;
            if (c.object.get("args")) |v|
                if (try validateDynamicString(result_alloc, v, try std.fmt.allocPrint(scratch, "{s}/args", .{path_prefix}))) |e| return e;
            if (c.object.get("result")) |v|
                if (try validateDynamicString(result_alloc, v, try std.fmt.allocPrint(scratch, "{s}/result", .{path_prefix}))) |e| return e;
            if (c.object.get("status")) |s| {
                if (s != .string)
                    return try validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/status", .{path_prefix}), "ToolCall.status must be a string: running | done | error");
                if (!std.mem.eql(u8, s.string, "running") and
                    !std.mem.eql(u8, s.string, "done") and
                    !std.mem.eql(u8, s.string, "error"))
                    return try validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/status", .{path_prefix}), "ToolCall.status must be one of: running | done | error");
            }
        } else if (std.mem.eql(u8, comp, "CodeBlock")) {
            const code = c.object.get("code") orelse
                return try validationError(result_alloc, "VALIDATION_FAILED", path_prefix, "CodeBlock component requires \"code\"");
            if (try validateDynamicString(result_alloc, code, try std.fmt.allocPrint(scratch, "{s}/code", .{path_prefix}))) |e| return e;
            if (c.object.get("lang")) |v|
                if (try validateDynamicString(result_alloc, v, try std.fmt.allocPrint(scratch, "{s}/lang", .{path_prefix}))) |e| return e;
        } else if (std.mem.eql(u8, comp, "Diff")) {
            const d = c.object.get("diff") orelse
                return try validationError(result_alloc, "VALIDATION_FAILED", path_prefix, "Diff component requires \"diff\" (unified-diff-v1 string)");
            if (try validateDynamicString(result_alloc, d, try std.fmt.allocPrint(scratch, "{s}/diff", .{path_prefix}))) |e| return e;
            if (c.object.get("path")) |v|
                if (try validateDynamicString(result_alloc, v, try std.fmt.allocPrint(scratch, "{s}/path", .{path_prefix}))) |e| return e;
        } else if (std.mem.eql(u8, comp, "ThinkingBlock")) {
            const t = c.object.get("text") orelse
                return try validationError(result_alloc, "VALIDATION_FAILED", path_prefix, "ThinkingBlock component requires \"text\"");
            if (try validateDynamicString(result_alloc, t, try std.fmt.allocPrint(scratch, "{s}/text", .{path_prefix}))) |e| return e;
            if (c.object.get("collapsed")) |v| {
                if (v != .bool)
                    return try validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/collapsed", .{path_prefix}), "ThinkingBlock.collapsed must be a boolean");
            }
        } else if (std.mem.eql(u8, comp, "Badge")) {
            if (try validateBadgeShape(result_alloc, scratch, c, path_prefix)) |e| return e;
        } else if (std.mem.eql(u8, comp, "Progress")) {
            if (try validateProgressShape(result_alloc, scratch, c, path_prefix)) |e| return e;
        } else if (std.mem.eql(u8, comp, "DataTable")) {
            if (try table.validateTableShape(result_alloc, scratch, c, path_prefix)) |e| return e;
        } else if (std.mem.eql(u8, comp, "Alert")) {
            if (try validateAlertShape(result_alloc, scratch, c, path_prefix)) |e| return e;
        } else if (std.mem.eql(u8, comp, "StreamingText")) {
            const p = c.object.get("path") orelse
                return try validationError(result_alloc, "VALIDATION_FAILED", path_prefix, "StreamingText component requires \"path\" (a data-model JSON pointer the renderer binds to)");
            if (p != .string or p.string.len == 0 or p.string[0] != '/')
                return try validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/path", .{path_prefix}), "StreamingText.path must be an absolute JSON pointer (\"/...\")");
        }
    }
    return null;
}

fn validateLocalAction(result_alloc: std.mem.Allocator, scratch: std.mem.Allocator, action: std.json.Value, path: []const u8) !?[]u8 {
    if (action != .object)
        return validationError(result_alloc, "VALIDATION_FAILED", path, "local action must be an object");
    const operation = action.object.get("operation") orelse
        return validationError(result_alloc, "VALIDATION_FAILED", path, "local action requires operation");
    const target = action.object.get("path") orelse
        return validationError(result_alloc, "VALIDATION_FAILED", path, "local action requires path");
    if (target != .string or !validBoundPointer(target.string) or !std.mem.startsWith(u8, target.string, "/local/"))
        return validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/path", .{path}), "local action path must be a valid JSON pointer under /local");

    if (operation == .string and std.mem.eql(u8, operation.string, "setPath")) {
        if (action.object.count() != 3)
            return validationError(result_alloc, "VALIDATION_FAILED", path, "setPath requires exactly operation, path, and scalar value");
        var fields = action.object.iterator();
        while (fields.next()) |entry| {
            const key = entry.key_ptr.*;
            if (!std.mem.eql(u8, key, "operation") and !std.mem.eql(u8, key, "path") and !std.mem.eql(u8, key, "value"))
                return validationError(result_alloc, "VALIDATION_FAILED", path, "setPath has an unsupported field");
        }
        const value = action.object.get("value") orelse
            return validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/value", .{path}), "setPath requires a scalar value");
        switch (value) {
            .null, .bool, .string => {},
            .integer => |n| if (n < -1000000 or n > 1000000)
                return validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/value", .{path}), "setPath numeric values must be between -1000000 and 1000000"),
            .float => |n| if (!std.math.isFinite(n) or n < -1000000 or n > 1000000)
                return validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/value", .{path}), "setPath numeric values must be finite and between -1000000 and 1000000"),
            .number_string => return validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/value", .{path}), "setPath numeric values must be finite and between -1000000 and 1000000"),
            else => return validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/value", .{path}), "setPath value must be a JSON scalar"),
        }
        return null;
    }
    if (operation == .string and std.mem.eql(u8, operation.string, "increment")) {
        if (action.object.count() < 2 or action.object.count() > 5)
            return validationError(result_alloc, "VALIDATION_FAILED", path, "increment accepts only operation, path, and optional delta/min/max");
        var fields = action.object.iterator();
        while (fields.next()) |entry| {
            const key = entry.key_ptr.*;
            if (!std.mem.eql(u8, key, "operation") and !std.mem.eql(u8, key, "path") and
                !std.mem.eql(u8, key, "delta") and !std.mem.eql(u8, key, "min") and !std.mem.eql(u8, key, "max"))
                return validationError(result_alloc, "VALIDATION_FAILED", path, "increment has an unsupported field");
        }
        if (action.object.get("delta")) |delta| if (delta != .integer or delta.integer < -1000 or delta.integer > 1000)
            return validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/delta", .{path}), "increment delta must be an integer from -1000 to 1000");
        for ([_][]const u8{ "min", "max" }) |field| {
            if (action.object.get(field)) |bound| if (bound != .integer or bound.integer < -1000000 or bound.integer > 1000000)
                return validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/{s}", .{ path, field }), "increment bounds must be integers from -1000000 to 1000000");
        }
        const min = action.object.get("min");
        const max = action.object.get("max");
        if (min == null and max == null)
            return validationError(result_alloc, "VALIDATION_FAILED", path, "increment requires an explicit min or max bound");
        if (min != null and max != null and min.?.integer > max.?.integer)
            return validationError(result_alloc, "VALIDATION_FAILED", path, "increment min must not exceed max");
        return null;
    }
    return validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/operation", .{path}), "operation must be setPath or increment");
}

fn validateBadgeShape(result_alloc: std.mem.Allocator, scratch: std.mem.Allocator, c: std.json.Value, prefix: []const u8) !?[]u8 {
    const label = c.object.get("label") orelse .null;
    const valid_label = switch (label) {
        .string => |s| s.len <= limits.max_badge_label and std.mem.trim(u8, s, " \t\r\n").len > 0,
        .object => |obj| blk: {
            const p = obj.get("@path") orelse break :blk false;
            break :blk obj.count() == 1 and p == .string and validBoundPointer(p.string);
        },
        else => false,
    };
    if (!valid_label)
        return validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/label", .{prefix}), "Badge.label must be a nonblank string of at most 128 UTF-8 bytes or a single @path binding with a valid non-root JSON pointer of at most 512 bytes");

    if (c.object.get("tone")) |tone| {
        if (tone == .string) {
            for ([_][]const u8{ "neutral", "info", "success", "warning", "error" }) |allowed| {
                if (std.mem.eql(u8, tone.string, allowed)) return null;
            }
        }
        return validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/tone", .{prefix}), "Badge.tone must be neutral, info, success, warning, or error");
    }
    return null;
}

fn validateProgressShape(result_alloc: std.mem.Allocator, scratch: std.mem.Allocator, c: std.json.Value, prefix: []const u8) !?[]u8 {
    const label = c.object.get("label") orelse .null;
    if (label != .string or label.string.len > 128 or std.mem.trim(u8, label.string, " \t\r\n").len == 0)
        return validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/label", .{prefix}), "Progress.label must be a nonblank literal string of at most 128 UTF-8 bytes");

    const value = c.object.get("value") orelse .null;
    const valid = switch (value) {
        .integer => |n| n >= 0 and n <= 100,
        .float => |n| std.math.isFinite(n) and n >= 0 and n <= 100,
        .number_string => |s| blk: {
            const n = std.fmt.parseFloat(f64, s) catch break :blk false;
            break :blk std.math.isFinite(n) and n >= 0 and n <= 100;
        },
        .object => |obj| blk: {
            const p = obj.get("@path") orelse break :blk false;
            break :blk obj.count() == 1 and p == .string and validBoundPointer(p.string);
        },
        else => false,
    };
    if (!valid)
        return validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/value", .{prefix}), "Progress.value must be a finite percentage between 0 and 100, or a single non-root @path binding");
    return null;
}

fn validateAlertShape(result_alloc: std.mem.Allocator, scratch: std.mem.Allocator, c: std.json.Value, prefix: []const u8) !?[]u8 {
    const text = c.object.get("text") orelse .null;
    const valid_text = switch (text) {
        .string => |s| s.len <= limits.max_alert_text and std.mem.trim(u8, s, " \t\r\n").len > 0,
        .object => |obj| blk: {
            const p = obj.get("@path") orelse break :blk false;
            break :blk obj.count() == 1 and p == .string and validBoundPointer(p.string);
        },
        else => false,
    };
    if (!valid_text)
        return validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/text", .{prefix}), "Alert.text must be a nonblank string of at most 512 UTF-8 bytes or a single @path binding with a valid non-root JSON pointer of at most 512 bytes");

    if (c.object.get("tone")) |tone| {
        if (tone == .string) {
            for ([_][]const u8{ "info", "success", "warning", "error" }) |allowed| {
                if (std.mem.eql(u8, tone.string, allowed)) return null;
            }
        }
        return validationError(result_alloc, "VALIDATION_FAILED", try std.fmt.allocPrint(scratch, "{s}/tone", .{prefix}), "Alert.tone must be info, success, warning, or error");
    }
    return null;
}
