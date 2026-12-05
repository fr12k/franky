const std = @import("std");

const Ast = std.zig.Ast;

/// @move marks a type as affine (move-only). Assigning/passing by value
/// invalidates the source binding. Unconsumed bindings at scope exit = leak error.
pub fn main() void {
    std.debug.print("zmc: comment-driven borrow checker scaffold\n", .{});
    std.debug.print("  Core logic: annotations.zig, cfg.zig, dataflow.zig, borrowck.zig\n", .{});
    std.debug.print("  Run tests: zig build test\n", .{});
}
