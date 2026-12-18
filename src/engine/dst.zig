const std = @import("std");
const testing = std.testing;
const types = @import("types.zig");
const Volume = @import("volume.zig");
const Reference = @import("reference.zig");
const SimStorage = @import("storage_sim.zig");
const Lab = @import("lab.zig");
const Record = @import("record.zig");
const Manifest = @import("manifest.zig");
const Segment = @import("segment.zig");
const Checkpoint = @import("checkpoint.zig");

const specimen: Lab.Geometry = .{
    .volume_id = @splat(0x64),
    .block_count = 4,
    .segment_max_bytes = 2 * Record.write_size + Record.seal_size,
};

const Interleaving = enum {
    write,
    discard,
    flush,
    create_snapshot,
    read_snapshot,
    delete_snapshot,
    toggle_pin,
    collect,
    crash,
    abort,
};

const Coverage = std.EnumSet(enum {
    stale_write,
    stale_discard,
    relocated,
    finished,
    aborted,
    crash_mid_copy,
    created_during_compaction,
    read_during_compaction,
    flushed_during_compaction,
    gc_during_compaction,
    deleted_during_compaction,
    reacquired_during_compaction,
    released_during_compaction,
    pin_blocked_gc,
    history_compacted,
});

pub const Result = struct {
    steps: u64,
    durable_seq: u64,
    logical_digest: [32]u8,
    coverage: Coverage,
};

const Operation = enum { flush, fua, checkpoint };
const Fault = enum { power_loss, torn_write, failed_sync };
const Outcome = enum { durable_only, unknown, lost_reply };

const Driver = struct {
    allocator: std.mem.Allocator,
    random: std.Random,
    disk: *SimStorage,
    reference: *Reference,
    current: ?*Volume,
    coverage: Coverage = .empty,
    reclaimed: bool = false,

    fn blockId(self: *Driver) types.BlockId {
        return .{ .value = self.random.uintLessThan(u64, specimen.block_count) };
    }

    fn write(self: *Driver) !void {
        try self.writeAt(self.blockId());
    }

    fn writeAt(self: *Driver, id: types.BlockId) !void {
        var data: types.Block = undefined;
        self.random.bytes(&data);

        const seq = try self.current.?.write(id, &data);
        try testing.expectEqual(try self.reference.write(id.value, &data), seq.value);
    }

    fn discard(self: *Driver) !void {
        try self.discardAt(self.blockId());
    }

    fn discardAt(self: *Driver, id: types.BlockId) !void {
        const seq = try self.current.?.discard(id);
        try testing.expectEqual(try self.reference.discard(id.value), seq.value);
    }

    fn checkBlock(self: *Driver, id: types.BlockId) !void {
        var actual: types.Block = undefined;
        try self.current.?.read(id, &actual);
        const expected = try self.reference.read(id.value);
        try testing.expectEqualSlices(u8, &expected, &actual);
    }

    fn commit(self: *Driver, operation: Operation) !void {
        const volume = self.current.?;
        switch (operation) {
            .flush => try testing.expectEqual(self.reference.flush(), (try volume.flush()).value),
            .fua => {
                const id = self.blockId();
                var data: types.Block = undefined;
                self.random.bytes(&data);
                const seq = try volume.fuaWrite(id, &data);
                try testing.expectEqual(try self.reference.fuaWrite(id.value, &data), seq.value);
            },
            .checkpoint => {
                _ = try volume.checkpoint();
                try testing.expectEqual(self.reference.flush(), volume.frontiers().durable.value);
            },
        }
    }

    fn checkFrontiers(self: *Driver) !void {
        const frontiers = self.current.?.frontiers();
        try testing.expectEqual(self.reference.accepted_seq, frontiers.accepted.value);
        try testing.expectEqual(self.reference.written_seq, frontiers.os_written.value);
        try testing.expectEqual(self.reference.durable_seq, frontiers.durable.value);
    }

    fn verifyRecovery(self: *Driver, outcome: Outcome) !void {
        const volume = self.current.?;
        const through = volume.frontiers().durable.value;
        try testing.expect(through >= self.reference.durable_seq);
        if (outcome == .lost_reply or (outcome == .unknown and through == self.reference.written_seq)) {
            _ = self.reference.flush();
        } else {
            try testing.expectEqual(self.reference.durable_seq, through);
        }
        self.reference.crash();
        try self.checkFrontiers();

        try self.checkViews();
        try self.checkHistory();
    }

    fn checkViews(self: *Driver) !void {
        const volume = self.current.?;
        for (0..specimen.block_count) |index| try self.checkBlock(.{ .value = index });
        try testing.expectEqual(self.reference.logicalDigest(), try volume.logicalDigest());

        var buffer: [types.max_snapshots]types.SnapshotId = undefined;
        const ids = try volume.snapshotIds(&buffer);
        try testing.expectEqual(self.reference.snapshotCount(), ids.len);
        for (ids, 0..) |id, i| {
            if (i > 0) try testing.expect(ids[i - 1].value < id.value);
            try testing.expect(self.reference.hasSnapshot(id));
            for (0..specimen.block_count) |index| try self.checkSnapshotBlock(id, .{ .value = index });
            try testing.expectEqual(try self.reference.snapshotLogicalDigest(id), try volume.snapshotLogicalDigest(id));
        }
    }

    fn checkHistory(self: *Driver) !void {
        const volume = self.current.?;
        if (self.reclaimed) {
            try testing.expectError(error.HistoryCompacted, volume.replayFullLog(self.allocator));
            return;
        }

        var full = try volume.replayFullLog(self.allocator);
        defer full.deinit();
        for (full.entries, 0..) |entry, index| {
            try testing.expectEqual(entry, try volume.map.get(.{ .value = index }));
        }
        try testing.expectEqual(volume.map.digest(), full.digest());
        if (self.reference.last_snapshot_id.value == 0)
            try testing.expectEqual(volume.manifest.record.root_digest, full.digest());
    }

    fn reopen(self: *Driver, outcome: Outcome) !void {
        const stale = self.current.?;
        self.current = null;
        stale.close() catch |err| if (err != error.InvalidHandle) return err;

        self.current = try Volume.open(self.allocator, self.disk.storage());
        try self.verifyRecovery(outcome);
    }

    fn crash(self: *Driver) !void {
        self.disk.crash();
        try self.reopen(.durable_only);
    }

    fn loseReply(self: *Driver, fua: bool) !void {
        try self.write();
        if (fua) {
            const id = self.blockId();
            var data: types.Block = undefined;
            self.random.bytes(&data);
            _ = try self.current.?.fuaWrite(id, &data);
            _ = try self.reference.write(id.value, &data);
        } else {
            _ = try self.current.?.flush();
        }

        self.disk.crash();
        try self.reopen(.lost_reply);
    }

    fn expectBlocked(self: *Driver) !void {
        const volume = self.current.?;
        const id = self.blockId();
        const data: types.Block = @splat(0x55);
        try testing.expectError(error.RecoveryRequired, volume.write(id, &data));
        try testing.expectError(error.RecoveryRequired, volume.discard(id));
        try testing.expectError(error.RecoveryRequired, volume.flush());
        try testing.expectError(error.RecoveryRequired, volume.fuaWrite(id, &data));
        try testing.expectError(error.RecoveryRequired, volume.checkpoint());
    }

    fn interrupt(self: *Driver, operation: Operation, fault: Fault) !void {
        try self.write();
        const volume = self.current.?;
        const id = self.blockId();
        var data: types.Block = undefined;
        if (operation == .fua) {
            self.random.bytes(&data);
            _ = try self.reference.write(id.value, &data);
        }

        const disk = self.disk;
        const sync_steps: u64 = if (volume.active.directory_synced) 1 else 2;
        const flush_steps = sync_steps + 8;
        const slot = self.random.uintLessThan(u64, Manifest.slot_count);
        const base = disk.step;

        switch (fault) {
            .power_loss => {
                const steps = switch (operation) {
                    .flush => flush_steps,
                    .fua => 10,
                    .checkpoint => flush_steps + 21,
                };
                disk.crash_at = base + self.random.intRangeAtMost(u64, 1, steps);
            },

            .torn_write => {
                const checkpoint_writes = [_]u64{ 1, 8, 9, 10, 14, 16, 18, 20 };
                disk.tear_at = base + switch (operation) {
                    .flush => sync_steps + 1 + 2 * slot,
                    .fua => 1,
                    .checkpoint => flush_steps + checkpoint_writes[self.random.uintLessThan(usize, checkpoint_writes.len)],
                };
            },

            .failed_sync => {
                const checkpoint_syncs = [_]u64{ 2, 5, 6, 11, 12, 15, 17, 19, 21 };
                disk.fail_sync_at = base + switch (operation) {
                    .flush => if (self.random.boolean()) 1 else sync_steps + 2 + 2 * slot,
                    .fua => 2,
                    .checkpoint => flush_steps + checkpoint_syncs[self.random.uintLessThan(usize, checkpoint_syncs.len)],
                };
            },
        }

        const expected = if (fault == .failed_sync) error.RecoveryRequired else error.PowerLoss;
        switch (operation) {
            .flush => try testing.expectError(expected, volume.flush()),
            .fua => try testing.expectError(expected, volume.fuaWrite(id, &data)),
            .checkpoint => try testing.expectError(expected, volume.checkpoint()),
        }

        if (fault == .failed_sync) {
            try self.expectBlocked();
            disk.crash();
        }
        try self.reopen(.unknown);
    }

    fn noSpace(self: *Driver) !void {
        self.disk.byte_limit = 0;
        try testing.expectError(error.NoSpaceLeft, self.write());
        try self.expectBlocked();
        self.disk.byte_limit = null;
        try self.crash();
    }

    fn createSnapshot(self: *Driver) !types.SnapshotId {
        const id = try self.current.?.createSnapshot();
        try testing.expectEqual(try self.reference.createSnapshot(), id);
        return id;
    }

    fn deleteSnapshot(self: *Driver, id: types.SnapshotId) !void {
        try self.current.?.deleteSnapshot(id);
        try self.reference.deleteSnapshot(id);
        try testing.expectError(error.SnapshotNotFound, self.current.?.snapshotLogicalDigest(id));
    }

    fn checkSnapshotBlock(self: *Driver, id: types.SnapshotId, block: types.BlockId) !void {
        var actual: types.Block = undefined;
        try self.current.?.readSnapshot(id, block, &actual);
        const expected = try self.reference.readSnapshot(id, block.value);
        try testing.expectEqualSlices(u8, &expected, &actual);
    }

    fn randomSnapshot(self: *Driver) !types.SnapshotId {
        const count = self.reference.snapshotCount();
        if (count == 0) return self.createSnapshot();
        return self.reference.snapshots[self.random.uintLessThan(usize, count)].id;
    }

    fn relocate(self: *Driver, id: types.BlockId) !void {
        const data = try self.reference.read(id.value);
        try testing.expectEqual(.relocated, try self.current.?.stepCompaction());
        _ = try self.reference.write(id.value, &data);
        try self.checkFrontiers();
        try self.checkBlock(id);
    }

    fn finish(self: *Driver) !void {
        try testing.expectEqual(.finished, try self.current.?.stepCompaction());
        _ = self.reference.flush();
        try self.checkFrontiers();
    }

    fn collect(self: *Driver, pinned: []const u64) !void {
        const volume = self.current.?;
        var plan = try volume.planGc(self.allocator);
        defer plan.deinit();
        for (plan.reclaimable_segments) |id| {
            try testing.expect(std.mem.findScalar(u64, pinned, id.value) == null);
        }

        const stats = try volume.collectGarbage(self.allocator);
        try testing.expectEqual(plan.reclaimable_segments.len, stats.segments);
        try testing.expectEqual(plan.reclaimable_checkpoints.len, stats.checkpoints);
        try testing.expectEqual(plan.reclaimable_bytes, stats.reclaimed_bytes);
        for (pinned) |id| _ = try self.disk.storage().statPath(&Segment.fileName(.{ .value = id }));
        for (plan.reclaimable_segments) |id| {
            try testing.expectError(error.FileNotFound, self.disk.storage().statPath(&Segment.fileName(id)));
        }

        if (stats.segments > 0) self.reclaimed = true;
        if (self.reclaimed or self.reference.written_seq == self.reference.durable_seq) try self.checkHistory();
    }

    const Reader = struct {
        token: ?Volume.ReadPin = null,
        segments: std.ArrayList(u64) = .empty,

        fn acquire(self: *Reader, driver: *Driver) !void {
            const volume = driver.current.?;
            self.token = try volume.acquireReadPin();
            for (volume.manifest.record.first_segment_id.value..volume.active.id.value + 1) |id| {
                try self.segments.append(driver.allocator, id);
            }
            for (0..specimen.block_count) |index| {
                const block: types.BlockId = .{ .value = index };
                if (try volume.map.get(block)) |entry| {
                    try self.segments.append(driver.allocator, entry.segment_id.value);
                }
                for (volume.snapshots[0..volume.snapshotCount()]) |*snapshot| {
                    const entry = try snapshot.map.get(block) orelse continue;
                    try self.segments.append(driver.allocator, entry.segment_id.value);
                }
            }
        }

        fn release(self: *Reader, driver: *Driver) !void {
            const volume = driver.current.?;
            try driver.collect(self.segments.items);
            volume.releaseReadPin(self.token.?);
            self.token = null;

            var unpinned = try volume.planGc(driver.allocator);
            defer unpinned.deinit();
            for (unpinned.reclaimable_segments) |id| {
                if (std.mem.findScalar(u64, self.segments.items, id.value) != null)
                    driver.coverage.insert(.pin_blocked_gc);
            }
            self.segments.clearRetainingCapacity();
        }
    };

    fn interleave(self: *Driver) !void {
        try self.commit(.checkpoint);
        const volume = self.current.?;
        const source = volume.active.id;
        const first = self.blockId();
        const second: types.BlockId = .{ .value = (first.value + 1) % specimen.block_count };
        try self.writeAt(first);
        try self.writeAt(second);
        _ = try self.createSnapshot();
        try testing.expect(try volume.beginCompaction(source));

        var reader: Reader = .{};
        defer reader.segments.deinit(self.allocator);

        for ([_]types.BlockId{ first, second }) |block| {
            try testing.expectEqual(.copied, try volume.stepCompaction());
            if (block.value == first.value) try reader.acquire(self);

            var stale: ?Interleaving = null;
            for (0..self.random.intRangeAtMost(usize, 1, 3)) |_| {
                const action = self.random.enumValue(Interleaving);
                switch (action) {
                    .write, .discard => {
                        if (action == .write) try self.writeAt(block) else try self.discardAt(block);
                        stale = action;
                    },

                    .flush => {
                        try self.commit(.flush);
                        self.coverage.insert(.flushed_during_compaction);
                    },

                    .create_snapshot => {
                        _ = try self.createSnapshot();
                        self.coverage.insert(.created_during_compaction);
                    },

                    .read_snapshot => {
                        try self.checkSnapshotBlock(try self.randomSnapshot(), self.blockId());
                        self.coverage.insert(.read_during_compaction);
                    },

                    .delete_snapshot => {
                        try self.deleteSnapshot(try self.randomSnapshot());
                        self.coverage.insert(.deleted_during_compaction);
                    },

                    .toggle_pin => {
                        if (reader.token == null) {
                            try reader.acquire(self);
                            self.coverage.insert(.reacquired_during_compaction);
                        } else {
                            try reader.release(self);
                            self.coverage.insert(.released_during_compaction);
                        }
                    },

                    .collect => {
                        try self.collect(reader.segments.items);
                        self.coverage.insert(.gc_during_compaction);
                    },

                    .crash => {
                        try self.crash();
                        self.coverage.insert(.crash_mid_copy);
                        return;
                    },

                    .abort => {
                        volume.abortCompaction();
                        try testing.expectError(error.NoCompaction, volume.stepCompaction());
                        self.coverage.insert(.aborted);
                        if (reader.token != null) try reader.release(self);
                        return self.crash();
                    },
                }

                try self.checkFrontiers();
            }

            if (stale) |change| {
                const segment = volume.active.id;
                const end = volume.active.offset;
                try testing.expectEqual(.skipped_stale, try volume.stepCompaction());
                try testing.expectEqual(segment, volume.active.id);
                try testing.expectEqual(end, volume.active.offset);
                try self.checkBlock(block);
                self.coverage.insert(if (change == .write) .stale_write else .stale_discard);
            } else {
                try self.relocate(block);
                self.coverage.insert(.relocated);
            }
            try self.checkFrontiers();
        }

        try self.finish();
        self.coverage.insert(.finished);
        if (reader.token != null) try reader.release(self);
        try self.collect(&.{});
        try self.crash();
        if (self.reclaimed) self.coverage.insert(.history_compacted);
    }

    fn expectCorruption(self: *Driver, path: []const u8, offset: u64) !void {
        try self.disk.corrupt(path, offset, 1);
        self.disk.crash();
        try testing.expectError(error.Corrupt, Volume.open(self.allocator, self.disk.storage()));
        try self.disk.corrupt(path, offset, 1);
        self.disk.crash();
    }

    fn corruptAcknowledged(self: *Driver) !void {
        try self.commit(.checkpoint);
        const id = self.blockId();
        try self.writeAt(id);
        const source = self.current.?.active.id;
        const snapshot = try self.createSnapshot();
        try testing.expect(try self.current.?.beginCompaction(source));
        try testing.expectEqual(.copied, try self.current.?.stepCompaction());
        try self.relocate(id);
        try self.finish();

        const slot = self.random.uintLessThan(u64, Manifest.slot_count);
        try self.disk.corrupt("manifest.mf", slot * Manifest.slot_size, 1);
        try self.crash();

        const volume = self.current.?;
        const record = volume.manifest.record;
        const location = (try volume.map.get(id)).?;
        try testing.expect(location.segment_id.value > source.value);
        self.current = null;
        try volume.close();
        self.disk.crash();

        var manifest = try Manifest.open(self.disk.storage(), specimen.volume_id);
        for (manifest.copies) |copy| try testing.expectEqualDeep(@as(?Manifest.Record, record), copy);
        try manifest.close();

        try self.expectCorruption(&Checkpoint.fileName(record.checkpoint_id), 12);
        try self.expectCorruption(&Checkpoint.snapshotName(snapshot), 12);
        try self.expectCorruption(&Segment.fileName(location.segment_id), location.offset + Record.header_size);
        try self.disk.corrupt("manifest.mf", slot * Manifest.slot_size, 1);
        try self.expectCorruption("manifest.mf", ((slot + 1) % Manifest.slot_count) * Manifest.slot_size);
    }
};

const Action = enum {
    read,
    write,
    discard,
    flush,
    fua,
    checkpoint,
    crash_write,
    crash_discard,
    crash_rotation,
    lost_flush,
    lost_fua,
    no_space,
    maintenance,
};

pub fn runSeed(allocator: std.mem.Allocator, seed: u64) !Result {
    var prng = std.Random.DefaultPrng.init(seed);
    var disk = SimStorage.init(allocator, seed);
    defer disk.deinit();
    disk.reorder_on_crash = true;
    errdefer std.debug.print("DST seed {d}, I/O step {d}\n", .{ seed, disk.step });

    var reference = try Reference.init(allocator, specimen.block_count);
    defer reference.deinit();
    var driver: Driver = .{
        .allocator = allocator,
        .random = prng.random(),
        .disk = &disk,
        .reference = &reference,
        .current = try Volume.init(allocator, disk.storage(), specimen),
    };
    defer if (driver.current) |volume| volume.close() catch {};

    var actions = [_]Action{
        .read,        .write,         .discard,        .flush,      .fua,      .checkpoint,
        .crash_write, .crash_discard, .crash_rotation, .lost_flush, .lost_fua, .no_space,
        .maintenance,
    };
    driver.random.shuffle(Action, &actions);
    for (actions) |action| {
        for (0..driver.random.uintLessThan(usize, 4)) |_| {
            switch (driver.random.uintLessThan(u8, 4)) {
                0 => try driver.checkBlock(driver.blockId()),
                1 => try driver.discard(),
                else => try driver.write(),
            }
        }

        switch (action) {
            .read => try driver.checkBlock(driver.blockId()),
            .write => try driver.write(),
            .discard => try driver.discard(),
            .flush => try driver.commit(.flush),
            .fua => try driver.commit(.fua),
            .checkpoint => try driver.commit(.checkpoint),
            .crash_write, .crash_discard, .crash_rotation => {
                if (action == .crash_discard) {
                    try driver.discard();
                } else {
                    const before = driver.current.?.active.id.value;
                    try driver.write();
                    if (action == .crash_rotation) {
                        while (driver.current.?.active.id.value == before) try driver.write();
                    }
                }
                try driver.crash();
            },
            .lost_flush, .lost_fua => try driver.loseReply(action == .lost_fua),
            .no_space => try driver.noSpace(),
            .maintenance => try driver.interleave(),
        }
        try driver.checkFrontiers();
    }

    var operations = [_]Operation{ .flush, .fua, .checkpoint };
    var faults = [_]Fault{ .power_loss, .torn_write, .failed_sync };
    driver.random.shuffle(Operation, &operations);
    for (operations) |operation| {
        driver.random.shuffle(Fault, &faults);
        for (faults) |fault| try driver.interrupt(operation, fault);
    }

    try driver.interleave();
    try driver.corruptAcknowledged();
    return .{
        .steps = disk.step,
        .durable_seq = reference.durable_seq,
        .logical_digest = reference.logicalDigest(),
        .coverage = driver.coverage,
    };
}

pub fn runBoundedSeed(allocator: std.mem.Allocator, seed: u64) !Result {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var disk = SimStorage.init(allocator, seed);
    defer disk.deinit();
    disk.reorder_on_crash = true;
    errdefer std.debug.print("bounded DST seed {d}, I/O step {d}\n", .{ seed, disk.step });

    const writes = random.intRangeAtMost(u64, 44, 56);
    const metadata = Lab.marker_size + Manifest.slot_size * Manifest.slot_count +
        Checkpoint.snapshotBytes(1) + Checkpoint.checkpointBytes(1, 1);
    const seals = 1 + (writes - 1) / 2;
    const target = metadata + (writes + 1) * Record.write_size + seals * Record.seal_size;
    var geometry = specimen;
    geometry.capacity_bytes = (target * 10 + 8) / 9;

    var reference = try Reference.init(allocator, geometry.block_count);
    defer reference.deinit();
    var driver: Driver = .{
        .allocator = allocator,
        .random = random,
        .disk = &disk,
        .reference = &reference,
        .current = try Volume.init(allocator, disk.storage(), geometry),
    };
    defer if (driver.current) |volume| volume.close() catch {};

    const hot = driver.blockId();
    const cold: types.BlockId = .{ .value = (hot.value + 1) % geometry.block_count };
    try driver.writeAt(hot);
    const snapshot = try driver.createSnapshot();
    const source = driver.current.?.active.id;
    var low = false;
    for (0..writes) |index| {
        try driver.writeAt(if (index == 0) cold else hot);
        const status = try driver.current.?.capacityStatus();
        if (status.pressure == .low_space) {
            try testing.expect(status.used_bytes >= geometry.capacity_bytes * 8 / 10);
            low = true;
        }
    }

    try testing.expect(low);
    try driver.commit(.flush);
    const full = try driver.current.?.capacityStatus();
    try testing.expectEqual(.hard_refusal, full.pressure);
    try testing.expectEqual(geometry.capacity_bytes * 9 / 10, full.used_bytes);
    try testing.expectError(error.NoSpaceLeft, driver.write());
    try driver.checkFrontiers();
    try driver.crash();

    const volume = driver.current.?;
    try testing.expectEqual(full, try volume.capacityStatus());
    try testing.expectError(error.NoSpaceLeft, driver.discard());
    try driver.commit(.checkpoint);
    var pinned = try volume.planGc(allocator);
    defer pinned.deinit();
    for (pinned.reclaimable_segments) |id| try testing.expect(id.value != 1);
    try driver.checkSnapshotBlock(snapshot, hot);

    try driver.deleteSnapshot(snapshot);
    try testing.expect(try volume.beginCompaction(null));
    try testing.expectEqual(source, volume.compaction.?.source);
    try testing.expectEqual(.copied, try volume.stepCompaction());
    try driver.relocate(cold);
    try driver.finish();
    const peak = try volume.capacityStatus();
    try testing.expect(peak.used_bytes > full.hard_refusal_bytes and peak.used_bytes <= geometry.capacity_bytes);
    try driver.collect(&.{});
    try testing.expect(driver.reclaimed);
    try testing.expectEqual(.normal, (try volume.capacityStatus()).pressure);
    try driver.commit(.fua);
    try driver.crash();

    return .{
        .steps = disk.step,
        .durable_seq = reference.durable_seq,
        .logical_digest = reference.logicalDigest(),
        .coverage = driver.coverage,
    };
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const bounded = args.len == 3 and std.mem.eql(u8, args[2], "--bounded");
    if (args.len != 2 and !bounded) return error.ExpectedSeed;
    const seed = try std.fmt.parseInt(u64, args[1], 0);
    const result = if (bounded) try runBoundedSeed(init.gpa, seed) else try runSeed(init.gpa, seed);
    std.debug.print("seed {d}, steps {d}, durable sequence {d}, logical digest {x}\n", .{
        seed, result.steps, result.durable_seq, result.logical_digest,
    });
}

test "seeded volume workloads preserve the acknowledged prefix" {
    var coverage: Coverage = .empty;
    for (0..64) |seed| {
        const result = try runSeed(testing.allocator, seed);
        coverage.setUnion(result.coverage);
    }
    try testing.expectEqual(Coverage.full, coverage);
}

test "bounded seeds recover from hard refusal and reclaim space with active snapshots" {
    for (0..16) |seed| _ = try runBoundedSeed(testing.allocator, seed);
}

test "replaying a seed reproduces steps, durable sequence and logical digest" {
    const first = try runSeed(testing.allocator, 147);
    const second = try runSeed(testing.allocator, 147);
    try testing.expectEqualDeep(first, second);
}

test "the default 64 MiB specimen reopens from a checkpoint after a crash" {
    var disk = SimStorage.init(testing.allocator, 64);
    defer disk.deinit();
    const geometry: Lab.Geometry = .{ .volume_id = @splat(7) };
    const volume = try Volume.init(testing.allocator, disk.storage(), geometry);
    const id: types.BlockId = .{ .value = types.default_specimen_blocks - 1 };
    const data: types.Block = @splat(0xa1);

    _ = try volume.write(id, &data);
    _ = try volume.flush();
    _ = try volume.checkpoint();
    disk.crash();
    try testing.expectError(error.InvalidHandle, volume.close());

    const recovered = try Volume.open(testing.allocator, disk.storage());
    defer recovered.close() catch @panic("volume close failed");
    var out: types.Block = undefined;
    try recovered.read(id, &out);
    try testing.expectEqual(data, out);
    try testing.expectEqual(1, recovered.frontiers().durable.value);
}
