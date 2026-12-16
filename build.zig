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

    const check = b.step("check", "Check the library, node, TUI, tests and crash lab without emitting binaries");
    const args = b.createModule(.{ .root_source_file = b.path("src/cmd/args.zig") });
    const commands: Commands = .{
        .b = b,
        .check = check,
        .defaults = .{
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{
                .{ .name = "millefeuille", .module = module },
                .{ .name = "args", .module = args },
            },
        },
    };
    const wipe = commands.executable("wipe-drill", "src/cmd/wipe_drill.zig");
    wipe.root_module.addImport("sqlite", sqlite);

    const vaxis = b.dependency("vaxis", .{ .target = target, .optimize = optimize });
    const tui = commands.executable("tui", "src/tui/main.zig");
    tui.root_module.addImport("vaxis", vaxis.module("vaxis"));

    const node = commands.executable("node", "src/cmd/node.zig");
    const bench = commands.executable("bench", "src/cmd/bench.zig");
    const demo = commands.executable("demo", "src/cmd/demo.zig");
    const drill = commands.executable("r2-drill", "src/cmd/r2_drill.zig");
    const interop = commands.executable("nbd-interop", "src/cmd/nbd_interop.zig");
    const crash = commands.executable("crash-lab", "src/cmd/crash_lab.zig");
    const smoke = commands.executable("node-smoke", "src/cmd/node_smoke.zig");

    for ([_]*std.Build.Step.Compile{ wipe, bench, node, tui, demo, drill, interop }) |exe| {
        b.installArtifact(exe);
    }

    const sqlite_step = b.step("test-sqlite", "Run SQLite recovery and drill tests");
    addTests(b, check, sqlite_step, "sqlite-tests", sqlite);
    addTests(b, check, sqlite_step, "wipe-tests", wipe.root_module);

    const test_step = b.step("test", "Run unit, simulation, node, TUI and Linux process crash tests");
    test_step.dependOn(sqlite_step);
    addTests(b, check, test_step, "bench-tests", bench.root_module);
    addTests(b, check, test_step, "engine-tests", module);
    addTests(b, check, test_step, "tui-tests", tui.root_module);
    addTests(b, check, test_step, "interop-tests", interop.root_module);

    const crash_lab = b.addRunArtifact(crash);
    crash_lab.has_side_effects = true;
    test_step.dependOn(&crash_lab.step);

    const smoke_run = b.addRunArtifact(smoke);
    smoke_run.addArtifactArg(node);
    smoke_run.addArtifactArg(tui);
    smoke_run.has_side_effects = true;
    test_step.dependOn(&smoke_run.step);
}

const Commands = struct {
    b: *std.Build,
    check: *std.Build.Step,
    defaults: std.Build.Module.CreateOptions,

    fn executable(self: Commands, comptime name: []const u8, path: []const u8) *std.Build.Step.Compile {
        var options = self.defaults;
        options.root_source_file = self.b.path(path);

        const exe: std.Build.ExecutableOptions = .{
            .name = "millefeuille-" ++ name,
            .root_module = self.b.createModule(options),
        };
        self.check.dependOn(&self.b.addExecutable(exe).step);
        return self.b.addExecutable(exe);
    }
};

fn addTests(b: *std.Build, check: *std.Build.Step, run: *std.Build.Step, name: []const u8, module: *std.Build.Module) void {
    const tests = b.addTest(.{ .name = name, .root_module = module });
    check.dependOn(&tests.step);
    run.dependOn(&b.addRunArtifact(tests).step);
}
