const std = @import("std");
const linux = std.os.linux;
const testing = std.testing;
const mf = @import("millefeuille");
const Volume = mf.Volume;
const PosixStorage = mf.PosixStorage;
const File = mf.Storage.File;

const allocator = std.heap.page_allocator;
const geometry: mf.Lab.Geometry = .{ .volume_id = @splat(7), .block_count = 8 };
const seven: mf.types.BlockId = .{ .value = 7 };
const a: mf.types.Block = @splat('A');
const b: mf.types.Block = @splat('B');

const Scenario = union(enum) {
    unflushed,
    data_write,
    data_sync,
    slot_write: usize,
    slot_sync: usize,
    before_reply,
    failed_sync,

    fn expectedSequence(self: Scenario) u64 {
        return switch (self) {
            .unflushed, .data_write, .data_sync, .failed_sync => 1,
            .slot_write, .slot_sync => |index| if (index == 0) 1 else 2,
            .before_reply => 2,
        };
    }
};

const CrashStorage = struct {
    posix: PosixStorage,
    scenario: Scenario,
    segment: File,
    manifest: File,
    data_end: u64,
    manifest_end: u64 = 0,

    fn observe(posix: *PosixStorage, file: File, event: PosixStorage.Event) error{InputOutput}!void {
        const self: *CrashStorage = @fieldParentPtr("posix", posix);
        if (file == self.segment) {
            switch (event) {
                .written_through => |end| {
                    if (self.scenario == .data_write and end == self.data_end) killSelf();
                },
                .before_sync => {
                    if (self.scenario == .failed_sync) return error.InputOutput;
                },
                .after_sync => {
                    if (self.scenario == .data_sync) killSelf();
                },
            }
        }

        if (file == self.manifest) {
            if (event == .written_through) self.manifest_end = event.written_through;
            const target = switch (self.scenario) {
                .slot_write => |slot| if (event == .written_through) slot else return,
                .slot_sync => |slot| if (event == .after_sync) slot else return,
                else => return,
            };
            if (self.manifest_end == (target + 1) * mf.Manifest.slot_size) killSelf();
        }
    }
};

fn killSelf() noreturn {
    _ = linux.kill(linux.getpid(), linux.SIG.KILL);
    linux.exit(2);
}

fn send(fd: File, byte: u8) !void {
    while (true) {
        const n = linux.write(fd, &.{byte}, 1);
        if (linux.errno(n) == .INTR) continue;
        if (n != 1) return error.PipeWriteFailed;
        return;
    }
}

fn receive(fd: File) !?u8 {
    var bytes: [1]u8 = undefined;
    while (true) {
        const n = linux.read(fd, &bytes, 1);
        if (linux.errno(n) == .INTR) continue;
        if (n == 0) return null;
        if (n != 1) return error.PipeReadFailed;
        return bytes[0];
    }
}

fn waitForKill(fd: File) !void {
    try send(fd, 'R');
    while (true) _ = linux.pause();
}

fn child(dir: std.Io.Dir, scenario: Scenario, pipe: File) !void {
    var wrapper: CrashStorage = .{
        .posix = .{ .dir = dir },
        .scenario = scenario,
        .segment = undefined,
        .manifest = undefined,
        .data_end = undefined,
    };
    const volume = try Volume.init(allocator, wrapper.posix.storage(), geometry);
    _ = try volume.write(seven, &a);
    try testing.expectEqual(1, (try volume.flush()).value);
    try send(pipe, 'A');

    wrapper.segment = volume.active.file;
    wrapper.manifest = volume.manifest.file;
    wrapper.data_end = volume.active.offset + mf.Record.write_size;
    wrapper.posix.observe = CrashStorage.observe;

    try testing.expectEqual(2, (try volume.write(seven, &b)).value);
    if (scenario == .unflushed) {
        var visible: mf.types.Block = undefined;
        try volume.read(seven, &visible);
        try testing.expectEqualSlices(u8, &b, &visible);
        return waitForKill(pipe);
    }

    if (scenario == .failed_sync) {
        try testing.expectError(error.RecoveryRequired, volume.flush());
        wrapper.posix.observe = null;
        try testing.expectError(error.RecoveryRequired, volume.write(seven, &a));
        try testing.expectError(error.RecoveryRequired, volume.flush());
        return waitForKill(pipe);
    }

    _ = try volume.flush();
    if (scenario == .before_reply) killSelf();
    try send(pipe, 'B');
    return error.MissedCrashBoundary;
}

fn reap(pid: linux.pid_t) !u32 {
    var status: i32 = undefined;
    while (true) {
        const rc = linux.waitpid(pid, &status, 0);
        if (linux.errno(rc) == .INTR) continue;
        if (rc != pid) return error.WaitFailed;
        return @bitCast(status);
    }
}

fn runChild(dir: std.Io.Dir, scenario: Scenario) !void {
    var pipe: [2]File = undefined;
    if (linux.pipe2(&pipe, .{ .CLOEXEC = true }) != 0) return error.PipeFailed;
    defer _ = linux.close(pipe[0]);

    const parent = linux.getpid();
    const rc = linux.fork();
    if (rc == 0) {
        _ = linux.close(pipe[0]);
        if (linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0) != 0 or
            linux.getppid() != parent) linux.exit(3);

        child(dir, scenario, pipe[1]) catch |err| {
            std.debug.print("crash lab child failed with {t}\n", .{err});
            linux.exit(1);
        };
        linux.exit(0);
    }

    _ = linux.close(pipe[1]);
    if (linux.errno(rc) != .SUCCESS) return error.ForkFailed;
    const pid: linux.pid_t = @intCast(rc);
    var reaped = false;
    defer if (!reaped) {
        _ = linux.kill(pid, .KILL);
        _ = reap(pid) catch @panic("could not reap crash lab child");
    };

    try testing.expectEqual(@as(?u8, 'A'), try receive(pipe[0]));
    if (scenario == .unflushed or scenario == .failed_sync) {
        try testing.expectEqual(@as(?u8, 'R'), try receive(pipe[0]));
        var posix: PosixStorage = .{ .dir = dir };
        try testing.expectError(error.VolumeLocked, Volume.open(allocator, posix.storage()));
        if (linux.kill(pid, .KILL) != 0) return error.KillFailed;
    }

    const status = try reap(pid);
    reaped = true;
    try testing.expect(linux.W.IFSIGNALED(status));
    try testing.expectEqual(linux.SIG.KILL, linux.W.TERMSIG(status));
    try testing.expectEqual(null, try receive(pipe[0]));
}

fn verify(volume: *Volume, sequence: u64, expected: *const mf.types.Block) !void {
    try testing.expectEqual(sequence, volume.frontiers().durable.value);
    var out: mf.types.Block = undefined;
    try volume.read(seven, &out);
    try testing.expectEqualSlices(u8, expected, &out);

    var full = try volume.replayFullLog(allocator);
    defer full.deinit();
    for (full.entries, 0..) |entry, index| {
        try testing.expectEqual(entry, try volume.map.get(.{ .value = index }));
    }
    try testing.expectEqual(volume.manifest.record.root_digest, full.digest());
}

fn exercise(dir: std.Io.Dir, scenario: Scenario) !void {
    errdefer std.debug.print("Linux crash case {any}\n", .{scenario});
    try runChild(dir, scenario);

    var posix: PosixStorage = .{ .dir = dir };
    const storage = posix.storage();
    const volume = try Volume.open(allocator, storage);
    const sequence = scenario.expectedSequence();
    {
        errdefer volume.close() catch {};
        try verify(volume, sequence, if (sequence == 1) &a else &b);
        _ = try volume.write(seven, &a);
        try testing.expectEqual(sequence + 1, (try volume.flush()).value);
    }
    try volume.close();

    const reopened = try Volume.open(allocator, storage);
    defer reopened.close() catch @panic("volume close failed");
    try verify(reopened, sequence + 1, &a);
}

fn flip(storage: mf.Storage, name: [:0]const u8, offset: u64) !void {
    const file = try storage.openFile(name);
    defer storage.closeFile(file) catch @panic("file close failed");
    var byte: [1]u8 = undefined;
    try storage.readExact(file, &byte, offset);
    byte[0] ^= 1;
    try storage.writeAll(file, &byte, offset);
    try storage.fsyncFile(file);
}

fn corrupt(dir: std.Io.Dir) !void {
    var posix: PosixStorage = .{ .dir = dir };
    const storage = posix.storage();
    const volume = try Volume.init(allocator, storage, geometry);
    _ = try volume.fuaWrite(seven, &a);
    const segment = mf.Segment.fileName(volume.active.id);
    const record = volume.manifest.record;
    try volume.close();

    try flip(storage, &segment, mf.Record.header_size);
    try testing.expectError(error.Corrupt, Volume.open(allocator, storage));
    try flip(storage, &segment, mf.Record.header_size);

    try flip(storage, "manifest.mf", 0);
    const repaired = try Volume.open(allocator, storage);
    try verify(repaired, 1, &a);
    try repaired.close();

    var manifest = try mf.Manifest.open(storage, geometry.volume_id);
    for (manifest.copies) |copy| try testing.expectEqualDeep(@as(?mf.Manifest.Record, record), copy);
    try manifest.close();

    try flip(storage, "manifest.mf", 0);
    try flip(storage, "manifest.mf", mf.Manifest.slot_size);
    try testing.expectError(error.Corrupt, Volume.open(allocator, storage));
}

fn runCase(io: std.Io, tmp: std.Io.Dir, scenario: ?Scenario) !void {
    var nonce: [12]u8 = undefined;
    io.random(&nonce);
    var buffer: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&buffer, "millefeuille-crash-{x}", .{nonce});
    try tmp.createDir(io, name, .fromMode(0o700));
    defer tmp.deleteTree(io, name) catch @panic("crash lab cleanup failed");

    const dir = try tmp.openDir(io, name, .{ .iterate = true });
    defer dir.close(io);
    if (scenario) |point| {
        try exercise(dir, point);
    } else {
        try corrupt(dir);
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const tmp = try std.Io.Dir.openDirAbsolute(io, "/tmp", .{});
    defer tmp.close(io);

    try runCase(io, tmp, .unflushed);
    try runCase(io, tmp, .data_write);
    try runCase(io, tmp, .data_sync);
    for (0..mf.Manifest.slot_count) |index| {
        try runCase(io, tmp, .{ .slot_write = index });
        try runCase(io, tmp, .{ .slot_sync = index });
    }
    try runCase(io, tmp, .before_reply);
    try runCase(io, tmp, .failed_sync);
    try runCase(io, tmp, null);
}
