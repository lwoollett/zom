const std = @import("std");

// Outlives build() so the Compile step can serialize it at config-exit
// (a stack temporary `&.{filter}` dangles and corrupts the config).
var test_filter_storage: [1][]const u8 = undefined;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Vendored, pinned SQLite reference backend (spec.md "Storage model").
    // The version is injected as a build option and cross-checked against
    // sqlite3_libversion() at Database.open, so a vendor bump cannot pass
    // silently.
    const sqlite_version = "3.45.3";

    const mod = b.addModule("zom", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addCSourceFile(.{
        .file = b.path("vendor/sqlite/sqlite3.c"),
        .flags = &.{ "-DSQLITE_THREADSAFE=1", "-DSQLITE_OMIT_DEPRECATED" },
    });
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "sqlite_version", sqlite_version);
    mod.addOptions("zom_build_options", build_options);

    const exe = b.addExecutable(.{
        .name = "zom",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "zom", .module = mod }},
        }),
    });
    b.installArtifact(exe);

    const run_step = b.step("run", "Run the app");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const bench_mod = b.createModule(.{
        .root_source_file = b.path("src/bench.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zom", .module = mod }},
    });
    const bench_exe = b.addExecutable(.{ .name = "zom-bench", .root_module = bench_mod });
    const bench_step = b.step("bench", "Run performance benchmarks");
    const bench_run = b.addRunArtifact(bench_exe);
    bench_step.dependOn(&bench_run.step);

    // Examples (zig build examples / zig build run-todo / run-kanban / run-monitor / run-auction-house)
    const examples_step = b.step("examples", "Build all example applications");
    inline for (.{ "todo-tui", "kanban-web", "remote-monitor", "auction-house" }) |name| {
        const ex_mod = b.createModule(.{
            .root_source_file = b.path("examples/" ++ name ++ "/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zom", .module = mod }},
        });
        const ex_exe = b.addExecutable(.{ .name = "zom-" ++ name, .root_module = ex_mod });
        const ex_install = b.addInstallArtifact(ex_exe, .{});
        examples_step.dependOn(&ex_install.step);

        const ex_run_step = b.step("run-" ++ name, "Run the " ++ name ++ " example");
        const ex_run_cmd = b.addRunArtifact(ex_exe);
        ex_run_cmd.step.dependOn(b.getInstallStep());
        ex_run_cmd.addPassthruArgs();
        ex_run_step.dependOn(&ex_run_cmd.step);
    }

    // Auction-house integration tests (examples/auction-house/auction_test.zig)
    const auction_test_mod = b.createModule(.{
        .root_source_file = b.path("examples/auction-house/auction_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zom", .module = mod }},
    });
    const auction_tests = b.addTest(.{ .root_module = auction_test_mod });
    const run_auction_tests = b.addRunArtifact(auction_tests);

    // Acceptance / behaviour / generative suites (tests/, own module
    // importing `zom` exactly like a consumer would).
    const tests_mod = b.createModule(.{
        .root_source_file = b.path("tests/all.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zom", .module = mod }},
    });
    const run_tests = b.addTest(.{ .root_module = tests_mod });
    const run_tests_run = b.addRunArtifact(run_tests);

    const mod_tests = b.addTest(.{ .root_module = mod });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    const exe_tests = b.addTest(.{ .root_module = exe.root_module });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    // -Dtest-filter=<substring>: run only matching tests. Useful because a
    // crashed test binary hangs `zig build test`'s listen-mode runner; with
    // a filter you can bisect quickly (or run the cached binary directly:
    // .zig-cache/o/*/test).
    if (b.option([]const u8, "test-filter", "Run only tests whose name contains this substring")) |f| {
        if (f.len > 0) {
            test_filter_storage[0] = b.dupe(f);
            const filters: []const []const u8 = &test_filter_storage;
            mod_tests.filters = filters;
            exe_tests.filters = filters;
            auction_tests.filters = filters;
            run_tests.filters = filters;
        }
    }

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_tests_run.step);
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&run_auction_tests.step);
}
