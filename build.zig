const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const run_step = b.step("run", "Run the CLI");
    const test_step = b.step("test", "Run unit tests");
    const fmt_step = b.step("fmt", "Format Zig code");

    // Create the main module
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Add ghostty-vt dependency
    if (b.lazyDependency("ghostty", .{})) |dep| {
        exe_mod.addImport("ghostty-vt", dep.module("ghostty-vt"));
    }

    // Add mvzr regex dependency
    if (b.lazyDependency("mvzr", .{})) |mvzr_dep| {
        exe_mod.addImport("mvzr", mvzr_dep.module("mvzr"));
    }

    // Build executable
    const exe = b.addExecutable(.{
        .name = "bootty",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    // Run command
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    run_step.dependOn(&run_cmd.step);

    const fmt_cmd = b.addSystemCommand(&.{ "zig", "fmt", "build.zig", "src" });
    fmt_step.dependOn(&fmt_cmd.step);

    // Tests
    const exe_unit_tests = b.addTest(.{
        .root_module = exe_mod,
    });
    const run_exe_unit_tests = b.addRunArtifact(exe_unit_tests);
    test_step.dependOn(&run_exe_unit_tests.step);
}
