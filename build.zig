const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("ziolog", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Unit tests on src/*.zig (re-export aggregator runs all sub-tests).
    const unit_tests = b.addTest(.{
        .root_module = mod,
    });
    const run_unit = b.addRunArtifact(unit_tests);

    // Integration tests live under tests/.
    const integ_mod = b.createModule(.{
        .root_source_file = b.path("tests/integration.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "ziolog", .module = mod }},
    });
    const integ_tests = b.addTest(.{
        .root_module = integ_mod,
    });
    const run_integ = b.addRunArtifact(integ_tests);

    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(&run_unit.step);
    test_step.dependOn(&run_integ.step);

    // Example: server. Logs five records on five different levels and
    // exits 0. Wired through `zig build run-example` so CI catches
    // any signature drift.
    const example_mod = b.createModule(.{
        .root_source_file = b.path("examples/server/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "ziolog", .module = mod }},
    });
    const example_exe = b.addExecutable(.{
        .name = "ziolog-server",
        .root_module = example_mod,
    });
    b.installArtifact(example_exe);
    const run_example = b.addRunArtifact(example_exe);
    if (b.args) |args| run_example.addArgs(args);
    const run_example_step = b.step("run-example", "Run examples/server");
    run_example_step.dependOn(&run_example.step);

    // Bench. Forced to ReleaseFast so a plain `zig build bench` gives
    // honest numbers regardless of any -Doptimize flag the caller
    // passes. Imports a fresh ReleaseFast-built copy of the package
    // rather than reusing `mod`.
    const bench_ziolog_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("bench/main.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .imports = &.{.{ .name = "ziolog", .module = bench_ziolog_mod }},
    });
    const bench_exe = b.addExecutable(.{
        .name = "ziolog-bench",
        .root_module = bench_mod,
    });
    const run_bench = b.addRunArtifact(bench_exe);
    const bench_step = b.step("bench", "Run logger benchmark in ReleaseFast");
    bench_step.dependOn(&run_bench.step);
}
