const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const vellum = b.addModule("vellum", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const unit_tests = b.addTest(.{ .root_module = vellum });
    const run_unit = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run vellum unit tests");
    test_step.dependOn(&run_unit.step);

    // Spec conformance runner (CommonMark 0.31.2 + GFM extensions).
    const spec_mod = b.createModule(.{
        .root_source_file = b.path("tests/spec_runner.zig"),
        .target = target,
        .optimize = optimize,
    });
    spec_mod.addImport("vellum", vellum);
    const spec_exe = b.addExecutable(.{
        .name = "vellum-spec",
        .root_module = spec_mod,
    });
    const run_spec = b.addRunArtifact(spec_exe);
    run_spec.addFileArg(b.path("tests/spec/commonmark-0.31.2.json"));
    run_spec.addFileArg(b.path("tests/spec/gfm-extensions.txt"));
    run_spec.addPassthruArgs();
    b.step("spec", "Run CommonMark 0.31.2 and GFM conformance tests").dependOn(&run_spec.step);

    // Benchmark executable.
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("tools/bench.zig"),
        .target = target,
        .optimize = optimize,
    });
    bench_mod.addImport("vellum", vellum);
    const bench_exe = b.addExecutable(.{
        .name = "vellum-bench",
        .root_module = bench_mod,
    });
    const run_bench = b.addRunArtifact(bench_exe);
    run_bench.addPassthruArgs();
    b.step("bench", "Run vellum throughput and O(n) scaling benchmarks").dependOn(&run_bench.step);
}
