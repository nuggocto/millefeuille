const testing = @import("std").testing;
const PosixStorage = @import("storage_posix.zig");
const SimStorage = @import("storage_sim.zig");
const Volume = @import("volume.zig");

pub fn runPosix(comptime exercise: anytype) !void {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var posix: PosixStorage = .{ .dir = tmp.dir };
    try exercise(posix.storage());
}

pub fn runSim(seed: u64, comptime exercise: anytype) !void {
    var sim = SimStorage.init(testing.allocator, seed);
    defer sim.deinit();
    try exercise(sim.storage());
}

pub fn runBoth(seed: u64, comptime exercise: anytype) !void {
    try runSim(seed, exercise);
    try runPosix(exercise);
}

pub fn restart(volume: *Volume) !*Volume {
    const storage = volume.lab.storage;
    try volume.close();
    if (storage.backend == .sim) storage.backend.sim.crash();
    return Volume.open(testing.allocator, storage);
}
