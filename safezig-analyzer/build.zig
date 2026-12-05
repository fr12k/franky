const std = @import("std");

pub const BUILD = struct {
    pub fn init() !void {
        // Entry point for zmc-check executable
        var exe = try std.build.executable("src/main.zig");
        try exe.entry("main");
    }
};
