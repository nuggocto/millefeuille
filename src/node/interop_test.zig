const std = @import("std");
const testing = std.testing;
const allocator = testing.allocator;
const types = @import("../engine/types.zig");
const Lab = @import("../engine/lab.zig");
const Volume = @import("../engine/volume.zig");
const Reference = @import("../engine/reference.zig");
const PosixStorage = @import("../engine/storage_posix.zig");
const Node = @import("node.zig");
const Nbd = @import("nbd.zig");
const Client = @import("node_client.zig");
const NbdClient = @import("nbd_test.zig").Client;
const Gate = @import("nbd_test.zig").Gate;

const geometry: Lab.Geometry = .{
    .volume_id = @splat(0x43),
    .block_count = 16,
    .segment_max_bytes = 32768,
};

const deadline: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };

const Pair = struct {
    volume: *Volume,
    node: *Node,
    server: *Nbd,
    binary: Client,
    disk: NbdClient,

    fn start(tmp: *const testing.TmpDir, posix: *PosixStorage, initialize: bool) !Pair {
        var control_buf: [108]u8 = undefined;
        var disk_buf: [108]u8 = undefined;
        const control_path = try std.fmt.bufPrint(&control_buf, ".zig-cache/tmp/{s}/node.sock", .{tmp.sub_path});
        const disk_path = try std.fmt.bufPrint(&disk_buf, ".zig-cache/tmp/{s}/nbd.sock", .{tmp.sub_path});

        const volume = if (initialize) try Volume.init(allocator, posix.storage(), geometry) else try Volume.open(allocator, posix.storage());
        errdefer volume.close() catch @panic("close failed");
        const node = try Node.init(allocator, testing.io, volume, .{
            .socket_path = control_path,
            .max_connections = 2,
            .max_in_flight = 2,
        });
        errdefer node.deinit() catch @panic("node cleanup failed");
        const server = try Nbd.init(allocator, node, .{ .socket_path = disk_path, .max_connections = 2 });
        errdefer server.deinit() catch @panic("NBD cleanup failed");

        var binary = try Client.connect(control_path);
        errdefer binary.close();
        binary.timeout_ns = 5 * std.time.ns_per_s;
        const disk = try NbdClient.connect(disk_path, 3);
        errdefer disk.close();
        try disk.info(7, "", geometry.block_count * types.block_size);

        return .{ .volume = volume, .node = node, .server = server, .binary = binary, .disk = disk };
    }

    fn close(self: *Pair) void {
        self.binary.close();
        self.disk.close();
        self.server.deinit() catch @panic("NBD cleanup failed");
        self.node.deinit() catch @panic("node cleanup failed");
        self.volume.close() catch @panic("close failed");
    }

    fn verify(self: *Pair, model: *const Reference) !void {
        const status = try self.binary.status();
        try testing.expect(status.healthy and !status.shutting_down);
        try testing.expectEqual(model.accepted_seq, status.accepted_seq);
        try testing.expectEqual(model.durable_seq, status.durable_seq);

        const snapshots = try self.binary.listSnapshots();
        try testing.expectEqual(model.snapshotCount(), snapshots.count);
        for (0..geometry.block_count) |index| {
            const id: types.BlockId = .{ .value = index };
            const expected = try model.read(index);
            var out: types.Block = undefined;
            try self.binary.read(id, &out);
            try testing.expectEqualSlices(u8, &expected, &out);
            try self.disk.read(index * types.block_size, &out);
            try testing.expectEqualSlices(u8, &expected, &out);

            for (snapshots.items()) |snapshot| {
                try self.binary.readSnapshot(snapshot, id, &out);
                try testing.expectEqualSlices(u8, &try model.readSnapshot(snapshot, index), &out);
            }
        }
    }
};

const Mutation = struct {
    kind: enum { write, fua, trim },
    id: types.BlockId,
    data: types.Block,
    sequence: u64 = 0,

    fn apply(self: *const Mutation, model: *Reference) !void {
        const seq = switch (self.kind) {
            .write => try model.write(self.id.value, &self.data),
            .fua => try model.fuaWrite(self.id.value, &self.data),
            .trim => try model.discard(self.id.value),
        };
        if (self.sequence != 0) try testing.expectEqual(self.sequence, seq);
    }
};

const Writer = struct {
    client: union(enum) { binary: *Client, disk: *NbdClient },
    start: *std.Io.Event,
    ready: std.Io.Event = .unset,
    outcome: anyerror!void = undefined,
    operations: [48]Mutation = undefined,

    fn prepare(self: *Writer, seed: u64, overlap: bool) void {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        const width: u64 = if (overlap) 4 else geometry.block_count / 2;
        const base: u64 = if (overlap or self.client == .binary) 0 else width;
        for (&self.operations, 0..) |*op, i| {
            const index = if (i < width) i else random.uintLessThan(u64, width);
            op.* = .{
                .kind = if (i < width) .write else switch (i % 7) {
                    0 => .trim,
                    3 => .fua,
                    else => .write,
                },
                .id = .{ .value = base + index },
                .data = undefined,
            };
            random.bytes(&op.data);
        }
    }

    fn run(self: *Writer) void {
        self.ready.set(testing.io);
        self.start.waitUncancelable(testing.io);
        self.outcome = self.writeAll();
    }

    fn writeAll(self: *Writer) !void {
        for (&self.operations, 1..) |*op, i| {
            switch (self.client) {
                .binary => |client| {
                    const seq = switch (op.kind) {
                        .write => try client.write(op.id, &op.data),
                        .fua => try client.fuaWrite(op.id, &op.data),
                        .trim => try client.discard(op.id),
                    };
                    op.sequence = seq.value;
                    if (i % 12 == 0) try testing.expect((try client.flush()).value >= seq.value);
                },
                .disk => |client| {
                    const offset = op.id.value * types.block_size;
                    if (op.kind == .trim) {
                        try client.request(4, 0, offset, types.block_size);
                        try client.result(0);
                    } else try client.write(offset, &op.data, @intFromBool(op.kind == .fua), 0);

                    if (i % 12 == 0) {
                        try client.request(3, 0, 0, 0);
                        try client.result(0);
                    }
                },
            }
        }
    }
};

fn concurrentRound(pair: *Pair, model: *Reference, seed: u64, overlap: bool) !void {
    var start: std.Io.Event = .unset;
    var binary: Writer = .{ .client = .{ .binary = &pair.binary }, .start = &start };
    var disk: Writer = .{ .client = .{ .disk = &pair.disk }, .start = &start };
    binary.prepare(2 * seed, overlap);
    disk.prepare(2 * seed + 1, overlap);

    {
        const first = try std.Thread.spawn(.{}, Writer.run, .{&binary});
        defer first.join();
        errdefer start.set(testing.io);
        const second = try std.Thread.spawn(.{}, Writer.run, .{&disk});
        defer second.join();
        binary.ready.waitUncancelable(testing.io);
        disk.ready.waitUncancelable(testing.io);
        start.set(testing.io);
    }
    try binary.outcome;
    try disk.outcome;

    var next: usize = 0;
    for (&binary.operations) |*op| {
        while (model.accepted_seq + 1 < op.sequence) {
            try testing.expect(next < disk.operations.len);
            try disk.operations[next].apply(model);
            next += 1;
        }
        try op.apply(model);
    }
    for (disk.operations[next..]) |*op| try op.apply(model);
    _ = model.flush();
}

fn restartWorkload(overlap: bool) !void {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var posix: PosixStorage = .{ .dir = tmp.dir };
    var model = try Reference.init(allocator, geometry.block_count);
    defer model.deinit();

    for (0..4) |round| {
        var pair = try Pair.start(&tmp, &posix, round == 0);
        defer pair.close();
        try pair.verify(&model);
        if (round == 3) break;

        try concurrentRound(&pair, &model, 100 + round, overlap);
        if (!overlap) {
            const id = try pair.binary.createSnapshot();
            try testing.expectEqual(try model.createSnapshot(), id);
        }
        try concurrentRound(&pair, &model, 200 + round, overlap);
        try pair.verify(&model);
        model.crash();
    }
}

test "partitioned binary and NBD writers preserve live and snapshot views across restarts" {
    try restartWorkload(false);
}

test "overlapping binary and NBD writes recover in the order assigned by the executor" {
    try restartWorkload(true);
}

const Drain = struct {
    node: *Node,
    server: *Nbd,
    done: std.Io.Event = .unset,

    fn run(self: *Drain) void {
        self.server.shutdown() catch @panic("NBD shutdown failed");
        self.node.shutdown() catch @panic("node shutdown failed");
        self.done.set(testing.io);
    }
};

const DurableWrite = struct {
    client: *Client,
    data: types.Block,
    result: anyerror!types.Sequence = undefined,

    fn run(self: *DurableWrite) void {
        self.result = self.client.fuaWrite(.{ .value = 1 }, &self.data);
    }
};

fn waitForBoth(node: *Node) !void {
    const end = deadline.toDeadline(testing.io);
    node.mutex.lockUncancelable(testing.io);
    defer node.mutex.unlock(testing.io);
    while (node.used < 2) try node.work.waitTimeout(testing.io, &node.mutex, end);
}

test "coordinated shutdown drains an NBD FUA and a binary FUA blocked on the same executor" {
    const Socket = @import("unix_socket.zig");
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var gate: Gate = .{ .posix = .{ .dir = tmp.dir } };
    const storage = gate.posix.storage();
    const a: types.Block = @splat('A');
    const b: types.Block = @splat('B');

    {
        var pair = try Pair.start(&tmp, &gate.posix, true);
        defer pair.close();
        defer gate.released.set(testing.io);
        gate.posix.observe = Gate.observe;
        try pair.disk.request(1, 1, 0, types.block_size);
        try Socket.sendAll(pair.disk.fd, &a, false);
        try gate.entered.waitTimeout(testing.io, deadline);

        var write: DurableWrite = .{ .client = &pair.binary, .data = b };
        {
            const writer = try std.Thread.spawn(.{}, DurableWrite.run, .{&write});
            defer writer.join();
            errdefer gate.released.set(testing.io);
            try waitForBoth(pair.node);
            try testing.expectError(error.QueueFull, pair.node.submit(.status, null));

            var drain: Drain = .{ .node = pair.node, .server = pair.server };
            const stopper = try std.Thread.spawn(.{}, Drain.run, .{&drain});
            defer stopper.join();
            defer gate.released.set(testing.io);
            try pair.server.stopping.waitTimeout(testing.io, deadline);
            try testing.expect(!drain.done.isSet());
            gate.released.set(testing.io);
            try pair.disk.result(0);
            try drain.done.waitTimeout(testing.io, deadline);
        }
        try testing.expectEqual(2, (try write.result).value);
        try testing.expectError(error.FileNotFound, storage.statPath("nbd.sock"));
        try testing.expectError(error.FileNotFound, storage.statPath("node.sock"));
    }

    var model = try Reference.init(allocator, geometry.block_count);
    defer model.deinit();
    _ = try model.fuaWrite(0, &a);
    _ = try model.fuaWrite(1, &b);
    var reopened = try Pair.start(&tmp, &gate.posix, false);
    defer reopened.close();
    try reopened.verify(&model);
}
