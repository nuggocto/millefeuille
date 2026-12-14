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

pub const Result = struct {
    steps: u64,
    durable_seq: u64,
    logical_digest: [32]u8,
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

    fn blockId(self: *Driver) types.BlockId {
        return .{ .value = self.random.uintLessThan(u64, specimen.block_count) };
    }

    fn write(self: *Driver) !void {
        const id = self.blockId();
        var data: types.Block = undefined;
        self.random.bytes(&data);

        const seq = try self.current.?.write(id, &data);
        try testing.expectEqual(try self.reference.write(id.value, &data), seq.value);
    }

    fn discard(self: *Driver) !void {
        const id = self.blockId();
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

        for (0..specimen.block_count) |index| try self.checkBlock(.{ .value = index });
        try testing.expectEqual(self.reference.logicalDigest(), try volume.logicalDigest());

        var full = try volume.replayFullLog(self.allocator);
        defer full.deinit();
        for (full.entries, 0..) |entry, index| {
            try testing.expectEqual(entry, try volume.map.get(.{ .value = index }));
        }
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

    fn expectCorruption(self: *Driver, path: []const u8, offset: u64) !void {
        try self.disk.corrupt(path, offset, 1);
        self.disk.crash();
        try testing.expectError(error.Corrupt, Volume.open(self.allocator, self.disk.storage()));
        try self.disk.corrupt(path, offset, 1);
        self.disk.crash();
    }

    fn corruptAcknowledged(self: *Driver) !void {
        const id = self.blockId();
        var data: types.Block = undefined;
        self.random.bytes(&data);
        _ = try self.current.?.write(id, &data);
        _ = try self.reference.write(id.value, &data);
        try self.commit(.checkpoint);

        const slot = self.random.uintLessThan(u64, Manifest.slot_count);
        try self.disk.corrupt("manifest.mf", slot * Manifest.slot_size, 1);
        try self.crash();

        const volume = self.current.?;
        const record = volume.manifest.record;
        const location = (try volume.map.get(id)).?;
        self.current = null;
        try volume.close();
        self.disk.crash();

        var manifest = try Manifest.open(self.disk.storage(), specimen.volume_id);
        for (manifest.copies) |copy| try testing.expectEqualDeep(@as(?Manifest.Record, record), copy);
        try manifest.close();

        try self.expectCorruption(&Checkpoint.fileName(record.checkpoint_id), 12);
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

    try driver.corruptAcknowledged();
    return .{
        .steps = disk.step,
        .durable_seq = reference.durable_seq,
        .logical_digest = reference.logicalDigest(),
    };
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedSeed;
    const seed = try std.fmt.parseInt(u64, args[1], 0);
    const result = try runSeed(init.gpa, seed);
    std.debug.print("seed {d}, steps {d}, durable sequence {d}, logical digest {x}\n", .{
        seed, result.steps, result.durable_seq, result.logical_digest,
    });
}

test "seeded volume workloads preserve the acknowledged prefix" {
    for (0..64) |seed| _ = try runSeed(testing.allocator, seed);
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
