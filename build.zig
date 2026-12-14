const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
    if (comptime !std.mem.eql(u8, builtin.zig_version_string, "0.17.1"))
        @compileError("Millefeuille requires Zig 0.17.1");

    const target = b.standardTargetOptions(.{});
    if (target.result.os.tag != .linux or target.result.cpu.arch != .x86_64)
        @panic("Millefeuille requires Linux x86_64");

    const optimize = b.standardOptimizeOption(.{});
    const module = b.addModule("millefeuille", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    b.installArtifact(b.addLibrary(.{
        .name = "millefeuille",
        .root_module = module,
    }));

    const crash_module = b.createModule(.{
        .root_source_file = b.path("src/crash_lab.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "millefeuille", .module = module }},
    });
    const crash_options: std.Build.ExecutableOptions = .{
        .name = "millefeuille-crash-lab",
        .root_module = crash_module,
    };

    const check = b.step("check", "Check the library, tests and crash lab without emitting binaries");
    check.dependOn(&b.addTest(.{ .root_module = module }).step);
    check.dependOn(&b.addExecutable(crash_options).step);

    const tests = b.addTest(.{ .root_module = module });
    const crash_lab = b.addRunArtifact(b.addExecutable(crash_options));
    crash_lab.has_side_effects = true;

    const test_step = b.step("test", "Run unit, simulation and Linux process crash tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&crash_lab.step);
}
