const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const a2ui_module = b.addModule("a2ui", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Unit tests for the validation layer.
    const test_module = b.createModule(.{
        .root_source_file = b.path("test/validation.test.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_module.addImport("a2ui", a2ui_module);
    const run_tests = b.addRunArtifact(b.addTest(.{
        .name = "a2ui-test",
        .root_module = test_module,
    }));
    const test_step = b.step("test", "Run A2UI validation unit tests");
    test_step.dependOn(&run_tests.step);

    // Contract tests — assert the public API surface is stable.
    const contract_module = b.createModule(.{
        .root_source_file = b.path("test/contract.test.zig"),
        .target = target,
        .optimize = optimize,
    });
    contract_module.addImport("a2ui", a2ui_module);
    const run_contract = b.addRunArtifact(b.addTest(.{
        .name = "a2ui-contract-test",
        .root_module = contract_module,
    }));
    test_step.dependOn(&run_contract.step);

    // Node renderer tests.
    const test_web_step = b.step("test-web", "Run A2UI renderer tests with Node");
    const run_web_tests = b.addSystemCommand(&.{
        "node",
        "--test",
        "--test-reporter=dot",
        "--test-reporter-destination=stdout",
        "test/renderer.test.js",
        "test/renderer-contract.test.js",
    });
    test_web_step.dependOn(&run_web_tests.step);
    test_step.dependOn(&run_web_tests.step);
}
