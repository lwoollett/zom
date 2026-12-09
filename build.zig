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
    // Pure JADE .scm front half (parse/IR/mapping analysis) shared by
    // the zom runtime facade (re-exported as zom.scm) and the converter
    // tool. A separate module so zom-convert stays sqlite-free; the
    // files compile once, here.
    const scm_mod = b.createModule(.{
        .root_source_file = b.path("src/scm/scm.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("scm", scm_mod);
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

    // Embedding-workload acceptance benchmark (zom_improvements.md):
    // load vs stream vs per-object at 20k x 768f32.
    const embed_bench_mod = b.createModule(.{
        .root_source_file = b.path("bench/embedding_workload.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zom", .module = mod }},
    });
    const repair_cli_mod = b.createModule(.{
        .root_source_file = b.path("src/repair_cli.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zom", .module = mod }},
    });
    const repair_cli_exe = b.addExecutable(.{ .name = "zom-repair", .root_module = repair_cli_mod });
    const repair_cli_install = b.addInstallArtifact(repair_cli_exe, .{});
    b.getInstallStep().dependOn(&repair_cli_install.step);
    const embed_bench_exe = b.addExecutable(.{ .name = "zom-bench-embedding", .root_module = embed_bench_mod });
    const embed_bench_step = b.step("bench-embedding", "Run the embedding-workload benchmark (stream vs get vs load)");
    const embed_bench_run = b.addRunArtifact(embed_bench_exe);
    embed_bench_step.dependOn(&embed_bench_run.step);

    // Examples (zig build examples / zig build run-auction-house)
    const examples_step = b.step("examples", "Build all example applications");
    inline for (.{ "auction-house", "jukebox", "museum", "till", "clinic", "garage", "pager", "dungeon" }) |name| {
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

    // Jukebox example tests (examples/jukebox/jukebox_test.zig)
    const jukebox_test_mod = b.createModule(.{
        .root_source_file = b.path("examples/jukebox/jukebox_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zom", .module = mod }},
    });
    const jukebox_tests = b.addTest(.{ .root_module = jukebox_test_mod });
    const run_jukebox_tests = b.addRunArtifact(jukebox_tests);

    // Museum example tests (examples/museum/museum_test.zig)
    const museum_test_mod = b.createModule(.{
        .root_source_file = b.path("examples/museum/museum_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zom", .module = mod }},
    });
    const museum_tests = b.addTest(.{ .root_module = museum_test_mod });
    const run_museum_tests = b.addRunArtifact(museum_tests);

    // Till example tests (examples/till/till_test.zig)
    const till_test_mod = b.createModule(.{
        .root_source_file = b.path("examples/till/till_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zom", .module = mod }},
    });
    const till_tests = b.addTest(.{ .root_module = till_test_mod });
    const run_till_tests = b.addRunArtifact(till_tests);

    // Clinic example tests (examples/clinic/clinic_test.zig)
    const clinic_test_mod = b.createModule(.{
        .root_source_file = b.path("examples/clinic/clinic_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zom", .module = mod }},
    });
    const clinic_tests = b.addTest(.{ .root_module = clinic_test_mod });
    const run_clinic_tests = b.addRunArtifact(clinic_tests);

    // Dungeon example tests (examples/dungeon/dungeon_test.zig) — the
    // graph + freeze showcase.
    const dungeon_test_mod = b.createModule(.{
        .root_source_file = b.path("examples/dungeon/dungeon_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zom", .module = mod }},
    });
    const dungeon_tests = b.addTest(.{ .root_module = dungeon_test_mod });
    const run_dungeon_tests = b.addRunArtifact(dungeon_tests);

    // Dungeon wire tests (examples/dungeon/dungeon_wire_test.zig) — the
    // remote face against a real authority.
    const dungeon_wire_test_mod = b.createModule(.{
        .root_source_file = b.path("examples/dungeon/dungeon_wire_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zom", .module = mod }},
    });
    const dungeon_wire_tests = b.addTest(.{ .root_module = dungeon_wire_test_mod });
    const run_dungeon_wire_tests = b.addRunArtifact(dungeon_wire_tests);

    // Bulk scan/load tests (tests/bulk_scan_test.zig) — loadChunked +
    // Limits.scan_friendly + streamInstances together.
    const lc_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/bulk_scan_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zom", .module = mod }},
    });
    const lc_tests = b.addTest(.{ .root_module = lc_test_mod });
    const run_lc_tests = b.addRunArtifact(lc_tests);

    // Durability configuration tests (tests/durability_test.zig).
    const durability_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/durability_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zom", .module = mod }},
    });
    const durability_tests = b.addTest(.{ .root_module = durability_test_mod });
    const run_durability_tests = b.addRunArtifact(durability_tests);

    // Protocol v12 seq wire tests (tests/seq_wire_test.zig) —
    // seq_append + seq_entries against a real authority.
    const seq_wire_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/seq_wire_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zom", .module = mod }},
    });
    const seq_wire_tests = b.addTest(.{ .root_module = seq_wire_test_mod });
    const run_seq_wire_tests = b.addRunArtifact(seq_wire_tests);

    // Real SIGKILL durability: child writer exe + the kill-test module
    // (the module receives the writer binary's install dir via env).
    const kill_writer_mod = b.createModule(.{
        .root_source_file = b.path("tests/kill_writer_main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zom", .module = mod }},
    });
    const kill_writer_exe = b.addExecutable(.{ .name = "zom-kill-writer", .root_module = kill_writer_mod });
    b.installArtifact(kill_writer_exe);
    // The test binary runs with the build root as CWD; hand the test an
    // ABSOLUTE install dir (b.root + zig-out/bin) so the child execve
    // survives any CWD drift inside the runner, and cannot silently
    // exec a binary relative to wherever the test process happens to
    // run (CYCLE-NOTES durability-kill follow-up). The run step still
    // depends on the install step, so zig-out/bin exists before the
    // test forks.
    // Linux-only: the harness drives fork/execve/SIGKILL through raw
    // Linux syscalls and reads /proc/self/exe — none of which exist on
    // macOS. The macOS CI legs compile everything else (1.0 audit).
    const run_durability_kill_tests = if (target.result.os.tag == .linux) blk: {
        const durability_kill_test_mod = b.createModule(.{
            .root_source_file = b.path("tests/durability_kill_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zom", .module = mod }},
        });
        const durability_kill_tests = b.addTest(.{ .root_module = durability_kill_test_mod });
        const run = b.addRunArtifact(durability_kill_tests);
        run.setEnvironmentVariable(
            "ZOM_KILL_WRITER",
            b.fmt("{s}/zig-out/bin", .{b.root.root_dir.path orelse "."}),
        );
        // The test needs the writer INSTALLED before it runs.
        run.step.dependOn(b.getInstallStep());
        break :blk run;
    } else null;

    // Garage example tests (examples/garage/garage_test.zig) — the
    // inheritance + remote-wire showcase.
    const garage_test_mod = b.createModule(.{
        .root_source_file = b.path("examples/garage/garage_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zom", .module = mod }},
    });
    const garage_tests = b.addTest(.{ .root_module = garage_test_mod });
    const run_garage_tests = b.addRunArtifact(garage_tests);

    // Pager example tests (examples/pager/pager_test.zig) — the
    // outbox + notification topic target showcase.
    const pager_test_mod = b.createModule(.{
        .root_source_file = b.path("examples/pager/pager_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zom", .module = mod }},
    });
    const pager_tests = b.addTest(.{ .root_module = pager_test_mod });
    const run_pager_tests = b.addRunArtifact(pager_tests);

    // Pager watch tests (examples/pager/watch_test.zig) — the remote
    // change-stream consumer (subscribe/poll live tail + replay-first).
    const watch_test_mod = b.createModule(.{
        .root_source_file = b.path("examples/pager/watch_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zom", .module = mod }},
    });
    const watch_tests = b.addTest(.{ .root_module = watch_test_mod });
    const run_watch_tests = b.addRunArtifact(watch_tests);

    // JADE → zom converter (tools/convert — plan docs/plans/jade-zom-converter.md).
    // The tool is zom-independent (pure text emission); its tests verify
    // the EMITTED shape against the real zom API, so they import zom.
    const convert_mod = b.createModule(.{
        .root_source_file = b.path("tools/convert/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "scm", .module = scm_mod }},
    });
    const convert_exe = b.addExecutable(.{ .name = "zom-convert", .root_module = convert_mod });
    const convert_install = b.addInstallArtifact(convert_exe, .{});
    const convert_step = b.step("convert", "Build the JADE .scm → zom converter");
    convert_step.dependOn(&convert_install.step);

    // `zig build convert-run -- <mode> <args…>`: corpus regression +
    // golden diffs live outside `zig build test` by design (paths are
    // cross-repo arguments, never vendored defaults).
    const convert_run_step = b.step("convert-run", "Run zom-convert (args pass through)");
    const convert_run_cmd = b.addRunArtifact(convert_exe);
    convert_run_cmd.step.dependOn(b.getInstallStep());
    convert_run_cmd.addPassthruArgs();
    convert_run_step.dependOn(&convert_run_cmd.step);

    // Converter unit tests: vendored fixtures only (mini.scm + pinned
    // expected output that compiles against zom like a consumer app).
    const convert_test_mod = b.createModule(.{
        .root_source_file = b.path("tools/convert/tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zom", .module = mod },
            .{ .name = "scm", .module = scm_mod },
        },
    });
    const convert_tests = b.addTest(.{ .root_module = convert_test_mod });
    const run_convert_tests = b.addRunArtifact(convert_tests);

    // JIZZ — the JADE Interpreter for Zig Zom (runtime-facsimile
    // Stages 1-2): load a .scm at runtime, drive descriptor-defined
    // classes and execute method bodies through the raw face.
    const jizz_mod = b.createModule(.{
        .root_source_file = b.path("tools/jizz/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zom", .module = mod }},
    });
    const jizz_exe = b.addExecutable(.{ .name = "zom-jizz", .root_module = jizz_mod });
    const jizz_install = b.addInstallArtifact(jizz_exe, .{});
    const jizz_step = b.step("jizz", "Build JIZZ — the JADE Interpreter for Zig Zom");
    jizz_step.dependOn(&jizz_install.step);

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
            convert_tests.filters = filters;
        }
    }

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_tests_run.step);
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&run_auction_tests.step);
    test_step.dependOn(&run_jukebox_tests.step);
    test_step.dependOn(&run_museum_tests.step);
    test_step.dependOn(&run_till_tests.step);
    test_step.dependOn(&run_clinic_tests.step);
    test_step.dependOn(&run_dungeon_tests.step);
    test_step.dependOn(&run_dungeon_wire_tests.step);
    test_step.dependOn(&run_durability_tests.step);
    test_step.dependOn(&run_seq_wire_tests.step);
    if (run_durability_kill_tests) |r| test_step.dependOn(&r.step);
    test_step.dependOn(&run_lc_tests.step);
    test_step.dependOn(&run_garage_tests.step);
    test_step.dependOn(&run_pager_tests.step);
    test_step.dependOn(&run_watch_tests.step);
    test_step.dependOn(&run_convert_tests.step);
}
