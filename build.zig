const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
    if (comptime !std.mem.eql(u8, builtin.zig_version_string, "0.17.1"))
        @compileError("Millefeuille requires Zig 0.17.1");

    const target = b.standardTargetOptions(.{});
    if (target.result.os.tag != .linux or target.result.cpu.arch != .x86_64)
        @panic("Millefeuille requires Linux x86_64");

    const module = b.addModule("millefeuille", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = b.standardOptimizeOption(.{}),
    });

    b.installArtifact(b.addLibrary(.{
        .name = "millefeuille",
        .root_module = module,
    }));

    const check = b.addTest(.{ .root_module = module });
    b.step("check", "Check the library and tests without emitting a binary").dependOn(&check.step);

    const tests = b.addTest(.{ .root_module = module });
    const run = b.addRunArtifact(tests);
    b.step("test", "Run unit and simulation tests").dependOn(&run.step);
}
