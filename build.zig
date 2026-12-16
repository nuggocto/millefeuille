const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
    if (comptime !std.mem.eql(u8, builtin.zig_version_string, "0.17.1"))
        @compileError("Millefeuille requires Zig 0.17.1");

    const target = b.standardTargetOptions(.{});
    if (target.result.os.tag != .linux or target.result.cpu.arch != .x86_64)
        @panic("Millefeuille requires Linux x86_64");

    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug symbols from executables") orelse false;
    const module = b.addModule("millefeuille", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const bindings = b.addTranslateC(.{
        .root_source_file = b.path("src/sqlite/sqlite.h"),
        .target = target,
        .optimize = optimize,
    });
    bindings.linkSystemLibrary("sqlite3", .{});

    const sqlite = b.addModule("sqlite", .{
        .root_source_file = b.path("src/sqlite/vfs.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "millefeuille", .module = module },
            .{ .name = "sqlite3", .module = bindings.createModule() },
        },
    });
    const wipe_options: std.Build.ExecutableOptions = .{
        .name = "millefeuille-wipe-drill",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cmd/wipe_drill.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{
                .{ .name = "millefeuille", .module = module },
                .{ .name = "sqlite", .module = sqlite },
            },
        }),
    };
    b.installArtifact(b.addExecutable(wipe_options));

    const bench_options: std.Build.ExecutableOptions = .{
        .name = "millefeuille-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cmd/bench.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{.{ .name = "millefeuille", .module = module }},
        }),
    };
    b.installArtifact(b.addExecutable(bench_options));
    const bench_tests = b.addTest(.{ .name = "bench-tests", .root_module = bench_options.root_module });

    const node_options: std.Build.ExecutableOptions = .{
        .name = "millefeuille-node",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cmd/node.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{.{ .name = "millefeuille", .module = module }},
        }),
    };
    const node = b.addExecutable(node_options);
    b.installArtifact(node);

    const vaxis = b.dependency("vaxis", .{ .target = target, .optimize = optimize });
    const tui_options: std.Build.ExecutableOptions = .{
        .name = "millefeuille-tui",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tui/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{
                .{ .name = "millefeuille", .module = module },
                .{ .name = "vaxis", .module = vaxis.module("vaxis") },
            },
        }),
    };
    const tui = b.addExecutable(tui_options);
    b.installArtifact(tui);

    const demo_options: std.Build.ExecutableOptions = .{
        .name = "millefeuille-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cmd/demo.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{.{ .name = "millefeuille", .module = module }},
        }),
    };
    b.installArtifact(b.addExecutable(demo_options));

    const drill_options: std.Build.ExecutableOptions = .{
        .name = "millefeuille-r2-drill",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cmd/r2_drill.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{.{ .name = "millefeuille", .module = module }},
        }),
    };
    b.installArtifact(b.addExecutable(drill_options));

    const interop_options: std.Build.ExecutableOptions = .{
        .name = "millefeuille-nbd-interop",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cmd/nbd_interop.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{.{ .name = "millefeuille", .module = module }},
        }),
    };
    b.installArtifact(b.addExecutable(interop_options));

    const crash_module = b.createModule(.{
        .root_source_file = b.path("src/cmd/crash_lab.zig"),
        .strip = strip,
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "millefeuille", .module = module }},
    });
    const crash_options: std.Build.ExecutableOptions = .{
        .name = "millefeuille-crash-lab",
        .root_module = crash_module,
    };

    const smoke_options: std.Build.ExecutableOptions = .{
        .name = "millefeuille-node-smoke",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cmd/node_smoke.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{.{ .name = "millefeuille", .module = module }},
        }),
    };

    const tests = b.addTest(.{ .name = "engine-tests", .root_module = module });
    const tui_tests = b.addTest(.{ .name = "tui-tests", .root_module = tui_options.root_module });
    const interop_tests = b.addTest(.{ .name = "interop-tests", .root_module = interop_options.root_module });
    const sqlite_tests = b.addTest(.{ .name = "sqlite-tests", .root_module = sqlite });
    const wipe_tests = b.addTest(.{ .name = "wipe-tests", .root_module = wipe_options.root_module });

    const check = b.step("check", "Check the library, node, TUI, tests and crash lab without emitting binaries");
    check.dependOn(&tests.step);
    check.dependOn(&b.addExecutable(smoke_options).step);
    check.dependOn(&b.addExecutable(node_options).step);
    check.dependOn(&b.addExecutable(tui_options).step);
    check.dependOn(&tui_tests.step);
    check.dependOn(&b.addExecutable(demo_options).step);
    check.dependOn(&b.addExecutable(drill_options).step);
    check.dependOn(&b.addExecutable(interop_options).step);
    check.dependOn(&interop_tests.step);
    check.dependOn(&b.addExecutable(crash_options).step);

    check.dependOn(&sqlite_tests.step);
    check.dependOn(&b.addExecutable(wipe_options).step);
    check.dependOn(&b.addExecutable(bench_options).step);
    check.dependOn(&bench_tests.step);

    check.dependOn(&wipe_tests.step);
    const wipe_run = b.addRunArtifact(wipe_tests);

    const sqlite_run = b.addRunArtifact(sqlite_tests);
    const sqlite_step = b.step("test-sqlite", "Run SQLite recovery and drill tests");
    sqlite_step.dependOn(&sqlite_run.step);
    sqlite_step.dependOn(&wipe_run.step);

    const crash_lab = b.addRunArtifact(b.addExecutable(crash_options));
    crash_lab.has_side_effects = true;

    const smoke = b.addRunArtifact(b.addExecutable(smoke_options));
    smoke.addArtifactArg(node);
    smoke.addArtifactArg(tui);
    smoke.has_side_effects = true;

    const test_step = b.step("test", "Run unit, simulation, node, TUI and Linux process crash tests");
    test_step.dependOn(sqlite_step);
    test_step.dependOn(&b.addRunArtifact(bench_tests).step);
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&b.addRunArtifact(tui_tests).step);
    test_step.dependOn(&b.addRunArtifact(interop_tests).step);
    test_step.dependOn(&crash_lab.step);
    test_step.dependOn(&smoke.step);
}
