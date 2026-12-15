const std = @import("std");
const testing = std.testing;
const allocator = testing.allocator;
const types = @import("../engine/types.zig");
const Lab = @import("../engine/lab.zig");
const PosixStorage = @import("../engine/storage_posix.zig");
const Volume = @import("../engine/volume.zig");
const Reference = @import("../engine/reference.zig");
const Node = @import("node.zig");
const Client = @import("node_client.zig");
const Socket = @import("unix_socket.zig");
const Protocol = @import("protocol.zig");

const geometry: Lab.Geometry = .{
    .volume_id = @splat(0x24),
    .block_count = 8,
    .segment_max_bytes = 16 * 1024,
};
const seven: types.BlockId = .{ .value = 7 };
const other: types.BlockId = .{ .value = 3 };
const a: types.Block = @splat('A');
const b: types.Block = @splat('B');

fn socketPath(tmp: *const testing.TmpDir, buffer: *[108]u8) ![:0]const u8 {
    return std.fmt.bufPrintSentinel(buffer, ".zig-cache/tmp/{s}/node.sock", .{tmp.sub_path}, 0);
}

fn checkViews(client: *Client, reference: *Reference) !void {
    const status = try client.status();
    try testing.expectEqual(geometry.block_count, status.block_count);
    try testing.expectEqual(reference.accepted_seq, status.accepted_seq);
    try testing.expectEqual(reference.written_seq, status.os_written_seq);
    try testing.expectEqual(reference.durable_seq, status.durable_seq);
    try testing.expectEqual(reference.snapshotCount(), status.snapshot_count);
    try testing.expect(status.healthy and !status.shutting_down);
    try testing.expectEqual(0, status.in_flight);
    try testing.expect(status.used_bytes > 0 and status.reserve_bytes > 0);
    try testing.expectEqual(geometry.capacity_bytes, status.capacity_bytes);
    try testing.expectEqual(.normal, status.pressure);

    const list = try client.listSnapshots();
    try testing.expectEqual(reference.snapshotCount(), list.count);
    var actual: types.Block = undefined;
    for (0..geometry.block_count) |index| {
        const block: types.BlockId = .{ .value = index };
        try client.read(block, &actual);
        try testing.expectEqualSlices(u8, &try reference.read(index), &actual);
        for (list.items()) |id| {
            try client.readSnapshot(id, block, &actual);
            try testing.expectEqualSlices(u8, &try reference.readSnapshot(id, index), &actual);
        }
    }
}

test "Unix socket workload and snapshots match the reference across a clean node restart" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var posix: PosixStorage = .{ .dir = tmp.dir };
    const storage = posix.storage();
    var path_buffer: [108]u8 = undefined;
    const path = try socketPath(&tmp, &path_buffer);
    var reference = try Reference.init(allocator, geometry.block_count);
    defer reference.deinit();

    {
        const volume = try Volume.init(allocator, storage, geometry);
        defer volume.close() catch @panic("close failed");
        const node = try Node.init(allocator, testing.io, volume, .{ .socket_path = path });
        defer node.deinit() catch @panic("node cleanup failed");
        var client = try Client.connect(path);
        defer client.close();
        var prng = std.Random.DefaultPrng.init(432);
        const random = prng.random();
        var data: types.Block = undefined;

        try checkViews(&client, &reference);
        for (0..geometry.block_count) |index| {
            random.bytes(&data);
            const seq = try client.write(.{ .value = index }, &data);
            try testing.expectEqual(try reference.write(index, &data), seq.value);
        }
        try testing.expectEqual(reference.flush(), (try client.flush()).value);
        const first = try client.createSnapshot();
        try testing.expectEqual(try reference.createSnapshot(), first);

        for (0..24) |index| {
            const id: types.BlockId = .{ .value = random.uintLessThan(u64, geometry.block_count) };
            random.bytes(&data);
            const expected = switch (index % 4) {
                0 => try reference.discard(id.value),
                1 => try reference.fuaWrite(id.value, &data),
                else => try reference.write(id.value, &data),
            };
            const actual = switch (index % 4) {
                0 => try client.discard(id),
                1 => try client.fuaWrite(id, &data),
                else => try client.write(id, &data),
            };
            try testing.expectEqual(expected, actual.value);
        }

        const second = try client.createSnapshot();
        try testing.expectEqual(try reference.createSnapshot(), second);
        try checkViews(&client, &reference);
        try client.deleteSnapshot(first);
        try reference.deleteSnapshot(first);
        try testing.expectError(error.SnapshotNotFound, client.readSnapshot(first, seven, &data));
        try testing.expectError(error.OutOfBounds, client.read(.{ .value = geometry.block_count }, &data));

        _ = try client.fuaWrite(seven, &a);
        _ = try reference.fuaWrite(seven.value, &a);
        _ = try client.write(seven, &b);
        _ = try reference.write(seven.value, &b);
        try checkViews(&client, &reference);

        var idle = try Client.connect(path);
        defer idle.close();
        _ = try idle.status();
        try client.shutdown();
        try node.shutdown();
        try testing.expectError(error.ShuttingDown, node.submit(.status, null));
        try testing.expectError(error.FileNotFound, storage.statPath("node.sock"));
    }

    reference.crash();
    const volume = try Volume.open(allocator, storage);
    defer volume.close() catch @panic("close failed");
    const node = try Node.init(allocator, testing.io, volume, .{ .socket_path = path });
    defer node.deinit() catch @panic("node cleanup failed");
    var client = try Client.connect(path);
    defer client.close();
    try checkViews(&client, &reference);
}

const Gate = struct {
    posix: PosixStorage,
    entered: std.Io.Event = .unset,
    unblocked: std.Io.Event = .unset,

    fn observe(posix: *PosixStorage, _: Socket.File, event: PosixStorage.Event) error{InputOutput}!void {
        if (event != .before_sync) return;
        const self: *Gate = @fieldParentPtr("posix", posix);
        self.entered.set(testing.io);
        self.unblocked.waitUncancelable(testing.io);
    }

    fn wait(self: *Gate) !void {
        try self.entered.waitTimeout(testing.io, .{
            .duration = .{ .clock = .awake, .raw = .fromSeconds(5) },
        });
    }

    fn release(self: *Gate) void {
        self.unblocked.set(testing.io);
    }
};

test "a socket timeout disconnects while the executor retains queued direct write buffers" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var gate: Gate = .{ .posix = .{ .dir = tmp.dir } };
    var path_buffer: [108]u8 = undefined;
    const path = try socketPath(&tmp, &path_buffer);
    const volume = try Volume.init(allocator, gate.posix.storage(), geometry);
    defer volume.close() catch @panic("close failed");
    gate.posix.observe = Gate.observe;
    const node = try Node.init(allocator, testing.io, volume, .{
        .socket_path = path,
        .max_in_flight = 2,
        .max_connections = 2,
    });
    defer node.deinit() catch @panic("node cleanup failed");
    defer gate.release();

    var client = try Client.connect(path);
    defer client.close();
    _ = try client.status();
    client.timeout_ns = 10 * std.time.ns_per_ms;
    try testing.expectError(error.OutcomeUnknown, client.fuaWrite(seven, &a));
    try gate.wait();
    try testing.expectError(error.ConnectionClosed, client.status());

    var queued: Protocol.Operation = .{ .fua_write = .{ .block_id = other, .data = b } };
    try testing.expectError(error.OutcomeUnknown, node.submit(queued, std.time.ns_per_ms));
    @memset(&queued.fua_write.data, 0);
    try testing.expectError(error.QueueFull, node.submit(.flush, null));

    var healthy = try Client.connect(path);
    defer healthy.close();
    try testing.expectError(error.QueueFull, healthy.status());
    gate.release();
    node.waitIdle();

    const status = try healthy.status();
    try testing.expectEqual(2, status.durable_seq);
    try testing.expectEqual(0, status.in_flight);
    var out: types.Block = undefined;
    try healthy.read(seven, &out);
    try testing.expectEqualSlices(u8, &a, &out);
    try healthy.read(other, &out);
    try testing.expectEqualSlices(u8, &b, &out);

    try testing.expectEqual(3, (try healthy.fuaWrite(other, &a)).value);
}

const Shutdown = struct {
    node: *Node,
    done: std.Io.Event = .unset,

    fn run(self: *Shutdown) void {
        self.node.shutdown() catch @panic("shutdown failed");
        self.done.set(testing.io);
    }
};

test "shutdown rejects new work and waits for blocked and queued writes before restart" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var gate: Gate = .{ .posix = .{ .dir = tmp.dir } };
    var path_buffer: [108]u8 = undefined;
    const path = try socketPath(&tmp, &path_buffer);
    const storage = gate.posix.storage();

    {
        const volume = try Volume.init(allocator, storage, geometry);
        defer volume.close() catch @panic("volume close failed");
        gate.posix.observe = Gate.observe;
        const node = try Node.init(allocator, testing.io, volume, .{ .socket_path = path, .max_in_flight = 2 });
        defer node.deinit() catch @panic("node cleanup failed");
        defer gate.release();

        var idle = try Client.connect(path);
        defer idle.close();
        _ = try idle.status();
        try Socket.sendAll(idle.fd.?, "MF", false);

        const timeout = std.time.ns_per_ms;
        const first: Protocol.Operation = .{ .fua_write = .{ .block_id = seven, .data = a } };
        const second: Protocol.Operation = .{ .fua_write = .{ .block_id = other, .data = b } };
        try testing.expectError(error.OutcomeUnknown, node.submit(first, timeout));
        try gate.wait();
        try testing.expectError(error.OutcomeUnknown, node.submit(second, timeout));

        var shutdown: Shutdown = .{ .node = node };
        const thread = try std.Thread.spawn(.{}, Shutdown.run, .{&shutdown});
        defer thread.join();
        defer gate.release();
        node.waitForShutdown();
        try testing.expectError(error.ShuttingDown, node.submit(.flush, null));
        try testing.expect(!shutdown.done.isSet());
        gate.release();
        shutdown.done.waitUncancelable(testing.io);
        try testing.expectError(error.FileNotFound, storage.statPath("node.sock"));
    }

    const recovered = try Volume.open(allocator, storage);
    defer recovered.close() catch @panic("volume close failed");
    try testing.expectEqual(2, recovered.frontiers().durable.value);
    var out: types.Block = undefined;
    try recovered.read(seven, &out);
    try testing.expectEqualSlices(u8, &a, &out);
    try recovered.read(other, &out);
    try testing.expectEqualSlices(u8, &b, &out);
}

test "bad frames close the offending connection and leave a healthy client usable" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var posix: PosixStorage = .{ .dir = tmp.dir };
    var path_buffer: [108]u8 = undefined;
    const path = try socketPath(&tmp, &path_buffer);
    const volume = try Volume.init(allocator, posix.storage(), geometry);
    defer volume.close() catch @panic("close failed");
    const node = try Node.init(allocator, testing.io, volume, .{ .socket_path = path });
    defer node.deinit() catch @panic("node cleanup failed");
    var client = try Client.connect(path);
    defer client.close();
    _ = try client.fuaWrite(seven, &a);

    const Damage = enum { magic, flags, oversized, checksum, truncated };
    for ([_]Damage{ .magic, .flags, .oversized, .checksum, .truncated }) |damage| {
        const fd = try Socket.connect(path);
        defer Socket.close(fd);
        var buffer: Protocol.Buffer = undefined;
        const request: Protocol.Request = .{
            .request_id = 123,
            .operation = .{ .write = .{ .block_id = seven, .data = b } },
        };
        const frame = Protocol.encodeRequest(&buffer, &request);
        switch (damage) {
            .magic => buffer[0] ^= 1,
            .flags => buffer[7] = 2,
            .oversized => std.mem.writeInt(u32, buffer[16..20], Protocol.max_payload + 1, .little),
            .checksum => buffer[frame.len - 1] ^= 1,
            .truncated => {},
        }
        const crc = std.hash.crc.@"CRC-32/ISCSI".hash(buffer[0..24]);
        std.mem.writeInt(u32, buffer[24..28], crc, .little);

        const size = switch (damage) {
            .magic, .flags, .oversized => Protocol.header_size,
            .checksum => frame.len,
            .truncated => frame.len - 1,
        };
        try Socket.sendAll(fd, frame[0..size], false);
        if (damage == .truncated) _ = std.os.linux.shutdown(fd, std.os.linux.SHUT.WR);
        const reply = Socket.receiveFrame(fd, &buffer, .{ .response = .write }, std.time.ns_per_s);
        try testing.expectError(error.ConnectionClosed, reply);

        var out: types.Block = undefined;
        try client.read(seven, &out);
        try testing.expectEqualSlices(u8, &a, &out);
        try testing.expectEqual(1, (try client.status()).accepted_seq);
    }

    const raw = try Socket.connect(path);
    defer Socket.close(raw);
    var buffer: Protocol.Buffer = undefined;
    const frame = Protocol.encodeRequest(&buffer, &.{ .request_id = 4242, .operation = .flush });
    try Socket.sendAll(raw, frame[0..5], false);
    try Socket.sendAll(raw, frame[5..], false);
    const reply = try Socket.receiveFrame(raw, &buffer, .{ .response = .flush }, std.time.ns_per_s);
    const decoded = try Protocol.decodeResponse(reply, .flush);
    try testing.expectEqual(4242, decoded.request_id);
    try testing.expectEqual(1, decoded.result.sequence.value);
}

test "connection limits refuse excess clients and a failed bind preserves the owner" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var posix: PosixStorage = .{ .dir = tmp.dir };
    var path_buffer: [108]u8 = undefined;
    const path = try socketPath(&tmp, &path_buffer);
    const volume = try Volume.init(allocator, posix.storage(), geometry);
    defer volume.close() catch @panic("close failed");
    try testing.expectError(error.InvalidConfig, Node.init(allocator, testing.io, volume, .{ .max_in_flight = 0 }));
    const config: Node.Config = .{ .socket_path = path, .max_connections = 1 };
    const node = try Node.init(allocator, testing.io, volume, config);
    defer node.deinit() catch @panic("node cleanup failed");
    try testing.expectError(error.AddressInUse, Socket.Listener.listen(path, 1));

    var first = try Client.connect(path);
    defer first.close();
    _ = try first.status();
    var extra = try Client.connect(path);
    defer extra.close();
    extra.timeout_ns = std.time.ns_per_s;
    try testing.expectError(error.ConnectionClosed, extra.status());
    try testing.expectEqual(1, (try first.fuaWrite(seven, &a)).value);
    try first.shutdown();
    try node.shutdown();
    try testing.expectError(error.ConnectFailed, Client.connect(path));
}

test "wire shutdown bypasses a full queue and an admitted socket write still receives its reply" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var gate: Gate = .{ .posix = .{ .dir = tmp.dir } };
    var path_buffer: [108]u8 = undefined;
    const path = try socketPath(&tmp, &path_buffer);
    const volume = try Volume.init(allocator, gate.posix.storage(), geometry);
    defer volume.close() catch @panic("close failed");
    gate.posix.observe = Gate.observe;
    const node = try Node.init(allocator, testing.io, volume, .{
        .socket_path = path,
        .max_in_flight = 1,
        .max_connections = 2,
    });
    defer node.deinit() catch @panic("node cleanup failed");
    defer gate.release();

    const writer = try Socket.connect(path);
    defer Socket.close(writer);
    var control = try Client.connect(path);
    defer control.close();
    control.timeout_ns = std.time.ns_per_s;

    var buffer: Protocol.Buffer = undefined;
    const request: Protocol.Request = .{
        .request_id = 17,
        .operation = .{ .fua_write = .{ .block_id = seven, .data = b } },
    };
    try Socket.sendAll(writer, Protocol.encodeRequest(&buffer, &request), false);
    try gate.wait();
    try testing.expectError(error.QueueFull, control.flush());
    try control.shutdown();
    try testing.expectError(error.ShuttingDown, node.submit(.status, null));
    gate.release();

    const bytes = try Socket.receiveFrame(writer, &buffer, .{ .response = .fua_write }, std.time.ns_per_s);
    const response = try Protocol.decodeResponse(bytes, .fua_write);
    try testing.expectEqual(request.request_id, response.request_id);
    try testing.expectEqual(.ok, response.code);
    try testing.expectEqual(1, response.result.sequence.value);

    try node.shutdown();
    try testing.expectEqual(1, volume.frontiers().durable.value);
}

fn startNode(memory: std.mem.Allocator, volume: *Volume, path: []const u8) !void {
    const node = try Node.init(memory, testing.io, volume, .{ .socket_path = path, .max_connections = 1 });
    defer node.deinit() catch @panic("node cleanup failed");
    _ = try node.submit(.status, std.time.ns_per_s);
}

test "failed starts release allocations and leave an existing socket untouched" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var posix: PosixStorage = .{ .dir = tmp.dir };
    var path_buffer: [108]u8 = undefined;
    const path = try socketPath(&tmp, &path_buffer);
    const volume = try Volume.init(allocator, posix.storage(), geometry);
    defer volume.close() catch @panic("close failed");

    {
        const owner = try Socket.Listener.listen(path, 1);
        defer owner.deinit() catch @panic("listener cleanup failed");
        try testing.expectError(error.AddressInUse, startNode(allocator, volume, path));
        const fd = try Socket.connect(path);
        Socket.close(fd);
    }

    try testing.checkAllAllocationFailures(allocator, startNode, .{ volume, path });
    try testing.expectError(error.FileNotFound, posix.storage().statPath("node.sock"));
}

test "a bounded observer stops waiting for a silent Unix socket" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [108]u8 = undefined;
    const path = try socketPath(&tmp, &buffer);
    const listener = try Socket.Listener.listen(path, 1);
    defer listener.deinit() catch @panic("listener cleanup failed");

    var client = try Client.connectBounded(path, std.time.ns_per_ms);
    defer client.close();
    try testing.expectError(error.OutcomeUnknown, client.status());
    try testing.expectError(error.ConnectionClosed, client.listSnapshots());
}

test "status observes an active relocation, a read pin and the sealed checkpoint" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var posix: PosixStorage = .{ .dir = tmp.dir };
    const volume = try Volume.init(allocator, posix.storage(), geometry);
    defer volume.close() catch @panic("close failed");

    _ = try volume.write(seven, &a);
    _ = try volume.write(other, &b);
    const checkpoint = try volume.checkpoint();
    try volume.adoptEpoch(.{ .value = 7 });
    const pin = try volume.acquireReadPin();
    defer volume.releaseReadPin(pin);

    try testing.expect(try volume.beginCompactionWithEpoch(.{ .value = 7 }, .{ .value = 1 }));
    try testing.expectEqual(.copied, try volume.stepCompactionWithEpoch(.{ .value = 7 }));
    try testing.expectEqual(.relocated, try volume.stepCompactionWithEpoch(.{ .value = 7 }));

    var buffer: [108]u8 = undefined;
    const path = try socketPath(&tmp, &buffer);
    const node = try Node.init(allocator, testing.io, volume, .{ .socket_path = path });
    defer node.deinit() catch @panic("node cleanup failed");
    var client = try Client.connect(path);
    defer client.close();

    const status = try client.status();
    try testing.expectEqual(7, status.write_epoch);
    try testing.expectEqual(checkpoint.value, status.checkpoint_id);
    try testing.expectEqual(2, status.checkpoint_seq);
    try testing.expectEqual(2, status.first_segment_id);
    try testing.expectEqual(2, status.last_segment_id);
    try testing.expectEqual(1, status.read_pins);
    try testing.expect(status.compaction_active);
    try testing.expectEqual(1, status.compaction_source_segment);
    try testing.expectEqual(1, status.compaction_cursor);
    try testing.expectEqual(2, status.compaction_candidates);
    try testing.expectEqual(3, status.accepted_seq);
    try testing.expectEqual(2, status.durable_seq);
}
