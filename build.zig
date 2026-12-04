const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const selever = b.addModule("selever", .{
        .root_source_file = b.path("src/selever.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "selever",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "selever", .module = selever }},
        }),
    });
    b.installArtifact(exe);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "selever", .module = selever }},
        }),
    });
    const run_tests = b.addRunArtifact(tests);
    b.step("test", "Run the test suite").dependOn(&run_tests.step);

    const bench = b.addExecutable(.{
        .name = "shim-latency",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/shim_latency.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_bench = b.addRunArtifact(bench);
    run_bench.addPassthruArgs();
    b.step("bench", "Compare shim and direct launch latency").dependOn(&run_bench.step);
}
