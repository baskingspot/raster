const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const mod = b.addModule("raster", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Everything below is developer-only. Returning early for a consumer keeps
    // testingx out of its fetch graph.
    if (b.pkg_hash.len != 0) return;

    // testingx provides the test runner and the bench engine. It is lazy
    // because only the root build uses it; a consumer never fetches it. On the
    // first configure pass it is not fetched yet, `dependencyLazy` returns
    // null, and the build runner fetches it and reruns this script.
    const testingx_dep = b.dependencyLazy("testingx", .{ .target = target }) catch null;
    const test_runner: ?std.Build.Step.Compile.TestRunner = if (testingx_dep) |dep|
        .{ .path = dep.path("src/runner.zig"), .mode = .simple }
    else
        null;

    const tests = b.addTest(.{ .root_module = mod, .test_runner = test_runner });
    const run_tests = b.addRunArtifact(tests);
    run_tests.addPassthruArgs();
    const test_step = b.step("test", "Run the unit tests");
    test_step.dependOn(&run_tests.step);

    // The benchmark suite. testingx builds it fast; the library gets its own
    // `.fast` module so rows never measure Debug code.
    if (b.lazyImport(@This(), "testingx")) |testingx| {
        const dep = testingx_dep orelse unreachable;
        const bench_mod = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = .fast,
        });
        const run_bench = testingx.addBench(b, .{
            .module = dep.module("testingx"),
            .root_source_file = b.path("src/bench.zig"),
            .imports = &.{.{ .name = "raster", .module = bench_mod }},
            .target = target,
        });
        run_bench.addPassthruArgs();
        const bench_step = b.step("bench", "Run benchmarks (fast by default)");
        bench_step.dependOn(&run_bench.step);
    }
}
