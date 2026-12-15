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
const other: mf.types.BlockId = .{ .value = 2 };
const snapshot: mf.types.SnapshotId = .{ .value = 1 };
const a: mf.types.Block = @splat('A');
const b: mf.types.Block = @splat('B');

const Creation = union(enum) {
    partial_snapshot,
    snapshot_write,
    snapshot_sync,
    partial_checkpoint,
    checkpoint_write,
    checkpoint_sync,
    slot_write: usize,
    slot_sync: usize,

    fn published(self: Creation) bool {
        return switch (self) {
            .slot_write, .slot_sync => |index| index >= 1,
            else => false,
        };
    }
};

const Deletion = enum { before_publish, published, unlinked };

const Scenario = union(enum) {
    unflushed,
    data_write,
    data_sync,
    slot_write: usize,
    slot_sync: usize,
    before_reply,
    failed_sync,
    create: Creation,
    delete: Deletion,
    compaction,
    low_space,

    fn expectedSequence(self: Scenario) u64 {
        return switch (self) {
            .unflushed, .data_write, .data_sync, .failed_sync => 1,
            .slot_write, .slot_sync => |index| if (index == 0) 1 else 2,
            .before_reply => 2,
            .create, .delete => 1,
            .compaction => 4,
            .low_space => 5,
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
    snapshot_file: ?File = null,
    checkpoint_file: ?File = null,

    fn observeCatalog(self: *CrashStorage, file: File, event: PosixStorage.Event) void {
        if (event == .created) {
            const path = event.created;
            if (file == self.snapshot_file) self.snapshot_file = null;
            if (file == self.checkpoint_file) self.checkpoint_file = null;
            const checkpoint_id: mf.types.CheckpointId = .{ .value = if (self.scenario == .delete) 2 else 1 };
            if (std.mem.eql(u8, path, &mf.Checkpoint.snapshotName(snapshot))) self.snapshot_file = file;
            if (std.mem.eql(u8, path, &mf.Checkpoint.fileName(checkpoint_id))) self.checkpoint_file = file;
            return;
        }

        if (self.scenario == .delete) {
            switch (self.scenario.delete) {
                .before_publish => if (file == self.checkpoint_file and event == .after_sync) killSelf(),
                .published => if (event == .before_unlink and
                    std.mem.eql(u8, event.before_unlink, &mf.Checkpoint.snapshotName(snapshot))) killSelf(),
                .unlinked => if (event == .unlinked and
                    std.mem.eql(u8, event.unlinked, &mf.Checkpoint.snapshotName(snapshot))) killSelf(),
            }
        }

        if (self.scenario == .create) {
            switch (self.scenario.create) {
                .partial_snapshot => if (file == self.snapshot_file and event == .written_through and
                    event.written_through < mf.Checkpoint.snapshotBytes(1)) killSelf(),
                .snapshot_write => if (file == self.snapshot_file and event == .written_through and
                    event.written_through == mf.Checkpoint.snapshotBytes(1)) killSelf(),
                .snapshot_sync => if (file == self.snapshot_file and event == .after_sync) killSelf(),
                .partial_checkpoint => if (file == self.checkpoint_file and event == .written_through and
                    event.written_through < mf.Checkpoint.checkpointBytes(1, 1)) killSelf(),
                .checkpoint_write => if (file == self.checkpoint_file and event == .written_through and
                    event.written_through == mf.Checkpoint.checkpointBytes(1, 1)) killSelf(),
                .checkpoint_sync => if (file == self.checkpoint_file and event == .after_sync) killSelf(),
                .slot_write, .slot_sync => {},
            }
        }
    }

    fn observe(posix: *PosixStorage, file: File, event: PosixStorage.Event) error{InputOutput}!void {
        const self: *CrashStorage = @fieldParentPtr("posix", posix);
        self.observeCatalog(file, event);
        if (file == self.segment) {
            switch (event) {
                .created, .before_unlink, .unlinked => {},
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
                .create => |point| switch (point) {
                    .slot_write => |slot| if (event == .written_through) slot else return,
                    .slot_sync => |slot| if (event == .after_sync) slot else return,
                    else => return,
                },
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

fn boundedGeometry() mf.Lab.Geometry {
    var bounded = geometry;
    bounded.segment_max_bytes = 2 * mf.Record.write_size + mf.Record.seal_size;
    const metadata = mf.Lab.marker_size + mf.Manifest.slot_count * mf.Manifest.slot_size +
        mf.Checkpoint.snapshotBytes(1) + mf.Checkpoint.checkpointBytes(1, 1);
    bounded.capacity_bytes = mf.Capacity.reserveBytes(bounded) + metadata +
        5 * mf.Record.write_size + 2 * mf.Record.seal_size;
    return bounded;
}

fn compactChild(volume: *Volume, pipe: File) !void {
    _ = try volume.write(other, &a);
    try testing.expectEqual(snapshot, try volume.createSnapshot());
    try testing.expect(try volume.beginCompaction(.{ .value = 1 }));
    try testing.expectEqual(.copied, try volume.stepCompaction());
    try testing.expectEqual(3, (try volume.fuaWrite(seven, &b)).value);
    try testing.expectEqual(.skipped_stale, try volume.stepCompaction());
    try testing.expectEqual(.copied, try volume.stepCompaction());
    try testing.expectEqual(.relocated, try volume.stepCompaction());
    try testing.expectEqual(4, (try volume.flush()).value);
    return waitForKill(pipe);
}

fn lowSpaceChild(volume: *Volume, pipe: File) !void {
    try testing.expectEqual(snapshot, try volume.createSnapshot());
    _ = try volume.write(other, &b);
    for (0..3) |_| _ = try volume.write(seven, &b);
    try testing.expectEqual(5, (try volume.flush()).value);
    try testing.expectEqual(.hard_refusal, (try volume.capacityStatus()).pressure);
    try testing.expectError(error.NoSpaceLeft, volume.write(seven, &a));
    return waitForKill(pipe);
}

fn child(dir: std.Io.Dir, scenario: Scenario, pipe: File) !void {
    var wrapper: CrashStorage = .{
        .posix = .{ .dir = dir },
        .scenario = scenario,
        .segment = undefined,
        .manifest = undefined,
        .data_end = undefined,
    };
    const layout = if (scenario == .low_space) boundedGeometry() else geometry;
    const volume = try Volume.init(allocator, wrapper.posix.storage(), layout);
    _ = try volume.write(seven, &a);
    try testing.expectEqual(1, (try volume.flush()).value);
    try send(pipe, 'A');

    if (scenario == .compaction) return compactChild(volume, pipe);
    if (scenario == .low_space) return lowSpaceChild(volume, pipe);
    if (scenario == .delete) try testing.expectEqual(snapshot, try volume.createSnapshot());

    wrapper.segment = volume.active.file;
    wrapper.manifest = volume.manifest.file;
    wrapper.data_end = volume.active.offset + mf.Record.write_size;
    wrapper.posix.observe = CrashStorage.observe;

    if (scenario == .create or scenario == .delete) {
        if (scenario == .create) {
            _ = try volume.createSnapshot();
        } else {
            try volume.deleteSnapshot(snapshot);
        }
        return error.MissedCrashBoundary;
    }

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
    if (scenario == .unflushed or scenario == .failed_sync or scenario == .compaction or scenario == .low_space) {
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
    try testing.expectEqual(volume.map.digest(), full.digest());
    if (volume.last_snapshot_id.value == 0) try testing.expectEqual(volume.manifest.record.root_digest, full.digest());
}

fn expectFile(storage: mf.Storage, name: [:0]const u8, present: bool) !void {
    if (present) {
        try testing.expectEqual(.regular, (try storage.statPath(name)).kind);
    } else {
        try testing.expectError(error.FileNotFound, storage.statPath(name));
    }
}

fn verifySnapshot(volume: *Volume, present: bool) !void {
    try testing.expectEqual(@as(usize, @intFromBool(present)), volume.snapshotCount());
    try expectFile(volume.lab.storage, &mf.Checkpoint.snapshotName(snapshot), present);
    var out: mf.types.Block = undefined;
    if (present) {
        try volume.readSnapshot(snapshot, seven, &out);
        try testing.expectEqualSlices(u8, &a, &out);
    } else {
        try testing.expectError(error.SnapshotNotFound, volume.readSnapshot(snapshot, seven, &out));
    }
}

fn verifyCatalog(volume: *Volume, scenario: Scenario) !void {
    const storage = volume.lab.storage;
    const committed = switch (scenario) {
        .create => |point| point.published(),
        .delete => |point| point != .before_publish,
        else => unreachable,
    };
    const next: u64 = if (scenario == .create) 1 else 2;
    const checkpoint_id = if (committed) next else next - 1;
    try testing.expectEqual(checkpoint_id, volume.manifest.record.checkpoint_id.value);
    try testing.expectEqual(checkpoint_id + 1, volume.active.id.value);
    try expectFile(storage, &mf.Checkpoint.fileName(.{ .value = next }), committed);
    try expectFile(storage, &mf.Segment.fileName(.{ .value = next + 1 }), committed);
    try verifySnapshot(volume, if (scenario == .create) committed else !committed);
}

fn recoverSpace(volume: *Volume) !void {
    try verifySnapshot(volume, true);
    const full = try volume.capacityStatus();
    try testing.expectEqual(.hard_refusal, full.pressure);
    try testing.expectError(error.NoSpaceLeft, volume.fuaWrite(seven, &a));
    try volume.deleteSnapshot(snapshot);
    try testing.expect(try volume.beginCompaction(null));
    try volume.finishCompaction();
    const peak = try volume.capacityStatus();
    try testing.expect(peak.used_bytes > full.hard_refusal_bytes and peak.used_bytes <= full.capacity_bytes);

    const stats = try volume.collectGarbage(allocator);
    try testing.expect(stats.segments >= 2);
    const after = try volume.capacityStatus();
    try testing.expectEqual(peak.used_bytes - stats.reclaimed_bytes, after.used_bytes);
    try testing.expectEqual(.normal, after.pressure);
}

fn exercise(dir: std.Io.Dir, scenario: Scenario) !void {
    errdefer std.debug.print("Linux crash case {any}\n", .{scenario});
    try runChild(dir, scenario);

    var posix: PosixStorage = .{ .dir = dir };
    const storage = posix.storage();
    if (scenario == .create or scenario == .delete) {
        const unlinked = scenario == .delete and scenario.delete == .unlinked;
        try expectFile(storage, &mf.Checkpoint.snapshotName(snapshot), !unlinked);
    }

    if (scenario == .create) {
        const size = (try storage.statPath(&mf.Checkpoint.snapshotName(snapshot))).size;
        if (scenario.create == .partial_snapshot) {
            try testing.expect(size > 0 and size < mf.Checkpoint.snapshotBytes(1));
        } else {
            try testing.expectEqual(mf.Checkpoint.snapshotBytes(1), size);
        }
        if (scenario.create == .partial_checkpoint) {
            const len = (try storage.statPath(&mf.Checkpoint.fileName(.{ .value = 1 }))).size;
            try testing.expect(len > 0 and len < mf.Checkpoint.checkpointBytes(1, 1));
        }
    }

    const volume = try Volume.open(allocator, storage);
    const sequence = scenario.expectedSequence();
    const next = if (scenario == .low_space) sequence + 2 else sequence + 1;
    const replacement = if (scenario == .create or scenario == .delete) &b else &a;
    {
        errdefer volume.close() catch {};
        try verify(volume, sequence, if (sequence == 1) &a else &b);
        switch (scenario) {
            .create, .delete => try verifyCatalog(volume, scenario),
            .compaction => {
                try verifySnapshot(volume, true);
                var out: mf.types.Block = undefined;
                try volume.read(other, &out);
                try testing.expectEqualSlices(u8, &a, &out);
                try volume.readSnapshot(snapshot, other, &out);
                try testing.expectEqualSlices(u8, &a, &out);
            },
            .low_space => try recoverSpace(volume),
            else => {},
        }
        _ = try volume.write(seven, replacement);
        try testing.expectEqual(next, (try volume.flush()).value);
    }
    try volume.close();

    const reopened = try Volume.open(allocator, storage);
    defer reopened.close() catch @panic("volume close failed");
    if (scenario == .low_space) {
        try testing.expectEqual(next, reopened.frontiers().durable.value);
        try verifySnapshot(reopened, false);
        var out: mf.types.Block = undefined;
        try reopened.read(seven, &out);
        try testing.expectEqualSlices(u8, &a, &out);
        try reopened.read(other, &out);
        try testing.expectEqualSlices(u8, &b, &out);
        try testing.expectError(error.HistoryCompacted, reopened.replayFullLog(allocator));
    } else {
        try verify(reopened, next, replacement);
        if (scenario == .create or scenario == .delete) try verifyCatalog(reopened, scenario);
    }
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

    for ([_]Creation{
        .partial_snapshot,   .snapshot_write,   .snapshot_sync,
        .partial_checkpoint, .checkpoint_write, .checkpoint_sync,
    }) |point| {
        try runCase(io, tmp, .{ .create = point });
    }
    for (0..mf.Manifest.slot_count) |index| {
        try runCase(io, tmp, .{ .create = .{ .slot_write = index } });
        try runCase(io, tmp, .{ .create = .{ .slot_sync = index } });
    }
    for ([_]Deletion{ .before_publish, .published, .unlinked }) |point| {
        try runCase(io, tmp, .{ .delete = point });
    }
    try runCase(io, tmp, .compaction);
    try runCase(io, tmp, .low_space);

    var status: i32 = undefined;
    try testing.expectEqual(linux.E.CHILD, linux.errno(linux.waitpid(-1, &status, linux.W.NOHANG)));
}
