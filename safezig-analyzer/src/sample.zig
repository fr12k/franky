const std = @import("std");

/// @move
pub const SafeBuffer = struct {
    len: usize,

    /// @consumes(self)
    pub fn deinit(self: SafeBuffer) void {
        _ = self;
    }

    pub fn printLen(self: *const SafeBuffer) void {
        std.debug.print("{d}\n", .{self.len});
    }
};

pub fn main() void {
    // 1. Valid ownership lifecycle
    var ok_buf = SafeBuffer{ .len = 16 };
    ok_buf.printLen();
    ok_buf.deinit();

    // 2. Use-after-move / double-consume bug
    var bad_buf = SafeBuffer{ .len = 32 };
    const moved_buf = bad_buf; // Ownership moves to `moved_buf`
    bad_buf.printLen();        // ERROR: use of moved value `bad_buf`
    moved_buf.deinit();
    moved_buf.deinit();        // ERROR: double-consume of `moved_buf`

    // 3. Resource leak (forgot `.deinit()`)
    var leaked_buf = SafeBuffer{ .len = 64 };
    leaked_buf.printLen();     // ERROR: unconsumed @move value leaks at end of scope
}
