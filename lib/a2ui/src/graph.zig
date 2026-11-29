//! Component graph validation — cycle detection and depth limits.

const std = @import("std");
const limits = @import("limits.zig");
const validation = @import("validation.zig");

const validationError = validation.validationError;

const GraphNode = struct {
    component: std.json.Value,
    visiting: bool = false,
    height: usize = 0,
};

const Graph = std.StringHashMap(GraphNode);

/// Check the effective surface, with incoming ids overriding prior definitions.
/// All values have already passed shape validation.
pub fn validateGraph(result_alloc: std.mem.Allocator, scratch: std.mem.Allocator, existing: []const std.json.Value, incoming: []const std.json.Value) !?[]u8 {
    var nodes = Graph.init(scratch);
    defer nodes.deinit();
    for ([_][]const std.json.Value{ existing, incoming }) |items| {
        for (items) |component| {
            try nodes.put(component.object.get("id").?.string, .{ .component = component });
            if (nodes.count() > limits.max_components)
                return validationError(result_alloc, "VALIDATION_FAILED", "/components", "surface exceeds 512 components");
        }
    }
    var it = nodes.valueIterator();
    while (it.next()) |node| {
        _ = graphHeight(&nodes, node, 1) catch |err| return validationError(result_alloc, "VALIDATION_FAILED", "/components", switch (err) {
            error.Cycle => "component graph contains a cycle",
            error.TooDeep => "component graph exceeds 32 levels",
            error.TooManyChildren => "component exceeds 512 child references",
        });
    }
    return null;
}

fn graphHeight(nodes: *Graph, node: *GraphNode, depth: usize) error{ Cycle, TooDeep, TooManyChildren }!usize {
    if (node.visiting) return error.Cycle;
    if (depth > limits.max_component_depth) return error.TooDeep;
    if (node.height != 0) {
        if (node.height > limits.max_component_depth - depth + 1) return error.TooDeep;
        return node.height;
    }
    node.visiting = true;
    var height: usize = 1;
    if (node.component.object.get("children")) |children| {
        if (children.array.items.len > limits.max_child_refs) return error.TooManyChildren;
        for (children.array.items) |child| {
            if (nodes.getPtr(child.string)) |next|
                height = @max(height, 1 + try graphHeight(nodes, next, depth + 1));
        }
    }
    if (node.component.object.get("child")) |child| {
        if (nodes.getPtr(child.string)) |next|
            height = @max(height, 1 + try graphHeight(nodes, next, depth + 1));
    }
    node.visiting = false;
    node.height = height;
    return height;
}
