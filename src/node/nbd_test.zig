const std = @import("std");
const testing = std.testing;
const allocator = testing.allocator;
const linux = std.os.linux;
const Nbd = @import("nbd.zig");
const Node = @import("node.zig");
const Socket = @import("unix_socket.zig");
const types = @import("../engine/types.zig");
const Volume = @import("../engine/volume.zig");
const Lab = @import("../engine/lab.zig");
const PosixStorage = @import("../engine/storage_posix.zig");
const Reference = @import("../engine/reference.zig");
const Capacity = @import("../engine/capacity.zig");

const block = 4096;
const max_payload = 262144;
const geometry: Lab.Geometry = .{
    .volume_id = @splat(1),
    .block_count = 64,
    .segment_max_bytes = 32768,
};

pub const Client = struct {
    fd: Socket.File,
    cookie: u64 = 0x123456789abcdef0,

    pub fn connect(path: []const u8, flags: u32) !Client {
        const fd = try Socket.connect(path);
        errdefer Socket.close(fd);
        const self: Client = .{ .fd = fd };
        var greeting: [18]u8 = undefined;
        try self.receive(&greeting);
        try testing.expectEqualSlices(u8, "NBDMAGICIHAVEOPT\x00\x03", &greeting);

        var data: [4]u8 = undefined;
        std.mem.writeInt(u32, &data, flags, .big);
        try Socket.sendAll(fd, &data, false);
        return self;
    }

    pub fn close(self: Client) void {
        Socket.close(self.fd);
    }

    fn receive(self: Client, out: []u8) !void {
        var ts: linux.timespec = undefined;
        if (linux.clock_gettime(.MONOTONIC, &ts) != 0) return error.ClockFailed;
        const deadline: u64 = @intCast((ts.sec + 5) * std.time.ns_per_s + ts.nsec);
        try Socket.readExact(self.fd, out, deadline);
    }

    fn expectClosed(self: Client) !void {
        var byte: [1]u8 = undefined;
        try testing.expectError(error.ConnectionClosed, self.receive(&byte));
    }

    fn option(self: Client, tag: u32, payload: []const u8) !void {
        var header: [16]u8 = undefined;
        @memcpy(header[0..8], "IHAVEOPT");
        std.mem.writeInt(u32, header[8..12], tag, .big);
        std.mem.writeInt(u32, header[12..16], @intCast(payload.len), .big);
        try Socket.sendAll(self.fd, &header, false);
        try Socket.sendAll(self.fd, payload, false);
    }

    fn reply(self: Client, tag: u32, code: u32, out: []u8) !void {
        var header: [20]u8 = undefined;
        try self.receive(&header);
        try testing.expectEqual(0x0003e889045565a9, std.mem.readInt(u64, header[0..8], .big));
        try testing.expectEqual(tag, std.mem.readInt(u32, header[8..12], .big));
        try testing.expectEqual(code, std.mem.readInt(u32, header[12..16], .big));
        try testing.expectEqual(out.len, std.mem.readInt(u32, header[16..20], .big));
        try self.receive(out);
    }

    pub fn info(self: Client, tag: u32, name: []const u8, size: u64) !void {
        var buffer: [4096]u8 = undefined;
        std.mem.writeInt(u32, buffer[0..4], @intCast(name.len), .big);
        @memcpy(buffer[4..][0..name.len], name);
        @memcpy(buffer[4 + name.len ..][0..6], "\x00\x02\x00\x01\x00\x03");
        try self.option(tag, buffer[0 .. 10 + name.len]);

        try self.reply(tag, 3, buffer[0..12]);
        try testing.expectEqual(0, std.mem.readInt(u16, buffer[0..2], .big));
        try verifyExport(buffer[2..12], size);
        try self.reply(tag, 3, buffer[0..14]);
        try testing.expectEqual(3, std.mem.readInt(u16, buffer[0..2], .big));
        try testing.expectEqual(block, std.mem.readInt(u32, buffer[2..6], .big));
        try testing.expectEqual(block, std.mem.readInt(u32, buffer[6..10], .big));
        try testing.expectEqual(max_payload, std.mem.readInt(u32, buffer[10..14], .big));

        try self.reply(tag, 3, buffer[0 .. 2 + name.len]);
        try testing.expectEqual(1, std.mem.readInt(u16, buffer[0..2], .big));
        try testing.expectEqualSlices(u8, name, buffer[2..][0..name.len]);
        try self.reply(tag, 1, &.{});
    }

    fn verifyExport(data: *const [10]u8, size: u64) !void {
        try testing.expectEqual(size, std.mem.readInt(u64, data[0..8], .big));
        try testing.expectEqual(0x002d, std.mem.readInt(u16, data[8..10], .big));
    }

    pub fn request(self: *Client, command: u16, flags: u16, offset: u64, length: u32) !void {
        self.cookie += 1;
        var header: [28]u8 = undefined;
        std.mem.writeInt(u32, header[0..4], 0x25609513, .big);
        std.mem.writeInt(u16, header[4..6], flags, .big);
        std.mem.writeInt(u16, header[6..8], command, .big);
        std.mem.writeInt(u64, header[8..16], self.cookie, .big);
        std.mem.writeInt(u64, header[16..24], offset, .big);
        std.mem.writeInt(u32, header[24..28], length, .big);
        try Socket.sendAll(self.fd, &header, false);
    }

    pub fn result(self: Client, expected: u32) !void {
        var header: [16]u8 = undefined;
        try self.receive(&header);
        try testing.expectEqual(0x67446698, std.mem.readInt(u32, header[0..4], .big));
        try testing.expectEqual(expected, std.mem.readInt(u32, header[4..8], .big));
        try testing.expectEqual(self.cookie, std.mem.readInt(u64, header[8..16], .big));
    }

    pub fn write(self: *Client, offset: u64, data: []const u8, flags: u16, expected: u32) !void {
        try self.request(1, flags, offset, @intCast(data.len));
        try Socket.sendAll(self.fd, data, false);
        try self.result(expected);
    }

    pub fn read(self: *Client, offset: u64, out: []u8) !void {
        try self.request(0, 0, offset, @intCast(out.len));
        try self.result(0);
        try self.receive(out);
    }

    fn disconnect(self: *Client) !void {
        try self.request(2, 0, 0, 0);
        try self.expectClosed();
    }
};

fn socketPath(tmp: *const testing.TmpDir, out: *[108]u8) ![]const u8 {
    return std.fmt.bufPrint(out, ".zig-cache/tmp/{s}/nbd.sock", .{tmp.sub_path});
}

const Fixture = struct {
    volume: *Volume,
    node: *Node,
    server: *Nbd,

    fn start(posix: *PosixStorage, path: []const u8, name: []const u8, initial: ?Lab.Geometry) !Fixture {
        const volume = if (initial) |g| try Volume.init(allocator, posix.storage(), g) else try Volume.open(allocator, posix.storage());
        errdefer volume.close() catch @panic("volume close failed");
        const node = try Node.init(allocator, testing.io, volume, .{ .max_in_flight = 1 });
        errdefer node.deinit() catch @panic("node cleanup failed");
        const server = try Nbd.init(allocator, node, .{ .socket_path = path, .export_name = name, .max_connections = 3 });
        return .{ .volume = volume, .node = node, .server = server };
    }

    fn close(self: Fixture) void {
        self.server.deinit() catch @panic("NBD cleanup failed");
        self.node.deinit() catch @panic("node cleanup failed");
        self.volume.close() catch @panic("volume close failed");
    }
};

test "fixed newstyle options negotiate a named export with and without zero padding" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var posix: PosixStorage = .{ .dir = tmp.dir };
    var buf: [108]u8 = undefined;
    const path = try socketPath(&tmp, &buf);
    const fixture = try Fixture.start(&posix, path, "disk", geometry);
    defer fixture.close();

    for ([_]u32{ 0, 2, 5 }) |flags| {
        const client = try Client.connect(path, flags);
        defer client.close();
        try client.expectClosed();
    }
    {
        const client = try Client.connect(path, 3);
        defer client.close();
        try client.option(3, "bad");
        try client.reply(3, 0x80000003, &.{});
        try client.option(3, "");
        var list: [8]u8 = undefined;
        try client.reply(3, 2, &list);
        try testing.expectEqualSlices(u8, "\x00\x00\x00\x04disk", &list);
        try client.reply(3, 1, &.{});

        for ([_]u32{ 5, 8, 10, 0xffffffff }) |tag| {
            try client.option(tag, "ignored");
            try client.reply(tag, 0x80000001, &.{});
        }
        try client.option(7, "\x00\x00\x00\x00\x00\x00");
        try client.reply(7, 0x80000006, &.{});
        for ([_][]const u8{ "", "\xff\xff\xff\xff\x00\x00", "\x00\x00\x00\x04disk\x00\x01", "\x00\x00\x00\x04disk\x00\x00X" }) |bad| {
            try client.option(6, bad);
            try client.reply(6, 0x80000003, &.{});
        }
        try client.info(6, "disk", max_payload);
        try client.option(2, "");
        try client.reply(2, 1, &.{});
        try client.expectClosed();
    }
    {
        const client = try Client.connect(path, 3);
        defer client.close();
        try client.option(1, "wrong");
        try client.expectClosed();
    }
    {
        const client = try Client.connect(path, 3);
        defer client.close();
        try Socket.sendAll(client.fd, "IHAVEOPT\x00\x00\x00\x07\x00\x00\x10\x01", false);
        try client.expectClosed();
    }
    {
        var client = try Client.connect(path, 3);
        defer client.close();
        try client.option(7, "\x00\x00\x00\x04disk\x00\x00");
        var data: [14]u8 = undefined;
        try client.reply(7, 3, data[0..12]);
        try client.reply(7, 3, &data);
        try client.reply(7, 1, &.{});
        try client.disconnect();
    }

    for ([_]u32{ 1, 3 }) |flags| {
        var client = try Client.connect(path, flags);
        defer client.close();
        try client.option(1, "disk");
        var data: [134]u8 = undefined;
        try client.receive(if (flags == 1) &data else data[0..10]);
        try Client.verifyExport(data[0..10], max_payload);
        if (flags == 1) try testing.expectEqualSlices(u8, &@as([124]u8, @splat(0)), data[10..]);
        try client.disconnect();
    }

    var client = try Client.connect(path, 3);
    defer client.close();
    try client.info(7, "disk", max_payload);
    try client.disconnect();
}

fn verify(client: *Client, reference: *Reference, node: *Node) !void {
    var data: [max_payload]u8 = undefined;
    try client.read(0, &data);
    for (0..geometry.block_count) |index| {
        try testing.expectEqualSlices(u8, &try reference.read(index), data[index * block ..][0..block]);
    }

    const status = (try node.submit(.status, null)).status;
    try testing.expectEqual(reference.accepted_seq, status.accepted_seq);
    try testing.expectEqual(reference.durable_seq, status.durable_seq);
}

test "multi-block reads writes trim FUA and flush match Reference across NBD restarts" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var posix: PosixStorage = .{ .dir = tmp.dir };
    var buf: [108]u8 = undefined;
    const path = try socketPath(&tmp, &buf);
    var reference = try Reference.init(allocator, geometry.block_count);
    defer reference.deinit();
    var prng = std.Random.DefaultPrng.init(771);
    const random = prng.random();

    {
        const fixture = try Fixture.start(&posix, path, "", geometry);
        defer fixture.close();
        var client = try Client.connect(path, 3);
        defer client.close();
        try client.info(7, "", max_payload);

        var data: [max_payload]u8 = undefined;
        random.bytes(&data);
        try client.write(0, &data, 1, 0);
        for (0..64) |index| _ = try reference.write(index, data[index * block ..][0..block]);
        _ = reference.flush();
        try verify(&client, &reference, fixture.node);

        for (0..32) |index| {
            const count = random.intRangeAtMost(usize, 1, 4);
            const first = random.uintLessThan(usize, 65 - count);
            const flags: u16 = @intFromBool(index % 3 == 0);
            if (index % 4 == 0) {
                try client.request(4, flags, first * block, @intCast(count * block));
                try client.result(0);
                for (first..first + count) |id| _ = try reference.discard(id);
            } else {
                random.bytes(data[0 .. count * block]);
                try client.write(first * block, data[0 .. count * block], flags, 0);
                for (0..count) |j| _ = try reference.write(first + j, data[j * block ..][0..block]);
            }
            if (flags == 1) _ = reference.flush();
            const status = (try fixture.node.submit(.status, null)).status;
            try testing.expectEqual(reference.durable_seq, status.durable_seq);
        }
        try client.request(3, 0, 0, 0);
        try client.result(0);
        _ = reference.flush();
        try client.write(0, data[0..block], 0, 0);
        _ = try reference.write(0, data[0..block]);
        try verify(&client, &reference, fixture.node);
        try client.disconnect();
    }

    reference.crash();
    const restarted = try Fixture.start(&posix, path, "", null);
    defer restarted.close();
    var client = try Client.connect(path, 3);
    defer client.close();
    try client.info(7, "", max_payload);
    try verify(&client, &reference, restarted.node);
}

test "bad NBD requests preserve alignment and oversized writes terminate only their stream" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var posix: PosixStorage = .{ .dir = tmp.dir };
    var buf: [108]u8 = undefined;
    const path = try socketPath(&tmp, &buf);
    const fixture = try Fixture.start(&posix, path, "", geometry);
    defer fixture.close();
    var client = try Client.connect(path, 3);
    defer client.close();
    try client.info(7, "", max_payload);

    const data: types.Block = @splat(0x56);
    for ([_]u16{ 0, 4 }) |cmd| {
        for ([_]u64{ 1, max_payload, std.math.maxInt(u64) - 4095 }) |offset| {
            try client.request(cmd, 0, offset, block);
            try client.result(22);
        }
        for ([_]u32{ 0, 513, max_payload + block }) |length| {
            try client.request(cmd, 0, 0, length);
            try client.result(22);
        }
        try client.request(cmd, 2, 0, block);
        try client.result(22);
    }
    try client.write(0, "", 0, 22);
    try client.write(0, data[0..513], 0, 22);
    try client.write(1, &data, 0, 22);
    try client.write(max_payload, &data, 0, 22);
    try client.write(0, &data, 2, 22);

    for ([_]struct { u16, u16, u64, u32 }{
        .{ 0, 1, 0, block },
        .{ 3, 0, 1, 0 },
        .{ 3, 1, 0, 0 },
        .{ 3, 0, 0, 1 },
        .{ 99, 0, 0, block },
    }) |case| {
        try client.request(case[0], case[1], case[2], case[3]);
        try client.result(22);
    }
    try testing.expectEqual(0, (try fixture.node.submit(.status, null)).status.accepted_seq);

    var bad = try Client.connect(path, 3);
    defer bad.close();
    try bad.info(7, "", max_payload);
    try bad.request(1, 0, 0, max_payload + 1);
    try bad.expectClosed();

    try client.write(0, &data, 1, 0);
    var out: types.Block = undefined;
    try client.read(0, &out);
    try testing.expectEqualSlices(u8, &data, &out);
    fixture.node.initiateShutdown();
    try client.request(3, 0, 0, 0);
    try client.result(108);
}

fn failSync(_: *PosixStorage, _: Socket.File, event: PosixStorage.Event) error{InputOutput}!void {
    if (event == .before_sync) return error.InputOutput;
}

test "NBD distinguishes reserve refusal from failed sync and latched recovery" {
    const data: types.Block = @splat(0x79);
    for ([_]bool{ false, true }) |fail| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var posix: PosixStorage = .{ .dir = tmp.dir };
        var buf: [108]u8 = undefined;
        const path = try socketPath(&tmp, &buf);
        var config = geometry;
        if (!fail) config.capacity_bytes = Capacity.minRequiredCapacity(config);
        const fixture = try Fixture.start(&posix, path, "", config);
        defer fixture.close();
        var client = try Client.connect(path, 3);
        defer client.close();
        try client.info(7, "", max_payload);

        if (fail) {
            posix.observe = failSync;
            try client.write(0, &data, 1, 5);
            try client.write(0, &data, 0, 5);
            try client.request(3, 0, 0, 0);
            try client.result(5);
            try testing.expect(!(try fixture.node.submit(.status, null)).status.healthy);
        } else {
            try client.write(0, &data, 1, 0);
            try client.write(block, &data, 1, 28);
            const status = (try fixture.node.submit(.status, null)).status;
            try testing.expect(status.healthy);
            try testing.expectEqual(1, status.accepted_seq);
        }
    }
}

pub const Gate = struct {
    posix: PosixStorage,
    entered: std.Io.Event = .unset,
    released: std.Io.Event = .unset,

    pub fn observe(posix: *PosixStorage, _: Socket.File, event: PosixStorage.Event) error{InputOutput}!void {
        if (event != .before_sync) return;
        const self: *Gate = @fieldParentPtr("posix", posix);
        self.entered.set(testing.io);
        self.released.waitUncancelable(testing.io);
    }
};

const Stop = struct {
    server: *Nbd,
    done: std.Io.Event = .unset,

    fn run(self: *Stop) void {
        self.server.shutdown() catch @panic("NBD shutdown failed");
        self.done.set(testing.io);
    }
};

test "shutdown joins blocked NBD FUA and flush requests and wakes idle readers" {
    const data: types.Block = @splat('z');
    for ([_]bool{ false, true }) |fua| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var gate: Gate = .{ .posix = .{ .dir = tmp.dir } };
        var buf: [108]u8 = undefined;
        const path = try socketPath(&tmp, &buf);
        {
            const fixture = try Fixture.start(&gate.posix, path, "", geometry);
            defer fixture.close();
            defer gate.released.set(testing.io);
            gate.posix.observe = Gate.observe;
            var client = try Client.connect(path, 3);
            defer client.close();
            try client.info(7, "", max_payload);
            var idle = try Client.connect(path, 3);
            defer idle.close();
            try idle.info(7, "", max_payload);

            if (fua) {
                try client.request(1, 1, 0, block);
                try Socket.sendAll(client.fd, &data, false);
            } else {
                try client.write(0, &data, 0, 0);
                try client.request(3, 0, 0, 0);
            }
            try gate.entered.waitTimeout(testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
            try idle.request(3, 0, 0, 0);
            try idle.result(5);

            var stop: Stop = .{ .server = fixture.server };
            const thread = try std.Thread.spawn(.{}, Stop.run, .{&stop});
            defer thread.join();
            defer gate.released.set(testing.io);
            try idle.expectClosed();
            try testing.expect(!stop.done.isSet());
            gate.released.set(testing.io);
            try client.result(0);
            stop.done.waitUncancelable(testing.io);
            try testing.expectError(error.FileNotFound, gate.posix.storage().statPath("nbd.sock"));
        }

        const volume = try Volume.open(allocator, gate.posix.storage());
        defer volume.close() catch @panic("volume close failed");
        try testing.expectEqual(1, volume.frontiers().durable.value);
        var out: types.Block = undefined;
        try volume.read(.{ .value = 0 }, &out);
        try testing.expectEqualSlices(u8, &data, &out);
    }
}

test "NBD shutdown wakes a worker when its client stops reading a large reply" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var posix: PosixStorage = .{ .dir = tmp.dir };
    var buf: [108]u8 = undefined;
    const path = try socketPath(&tmp, &buf);
    const fixture = try Fixture.start(&posix, path, "", geometry);
    defer fixture.close();
    var client = try Client.connect(path, 3);
    defer client.close();
    try client.info(7, "", max_payload);
    try client.request(0, 0, 0, max_payload);
    try client.result(0);

    var stop: Stop = .{ .server = fixture.server };
    const thread = try std.Thread.spawn(.{}, Stop.run, .{&stop});
    defer thread.join();
    errdefer _ = linux.shutdown(client.fd, linux.SHUT.RDWR);
    try stop.done.waitTimeout(testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try testing.expectError(error.FileNotFound, posix.storage().statPath("nbd.sock"));
}

test "one FUA publishes both blocks and a damaged second block fails the entire read" {
    const Record = @import("../engine/record.zig");
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var posix: PosixStorage = .{ .dir = tmp.dir };
    var buf: [108]u8 = undefined;
    const path = try socketPath(&tmp, &buf);
    const fixture = try Fixture.start(&posix, path, "", geometry);
    defer fixture.close();
    var client = try Client.connect(path, 3);
    defer client.close();
    try client.info(7, "", max_payload);

    const data: [2 * block]u8 = @splat(0x71);
    try client.write(0, &data, 1, 0);
    const storage = posix.storage();
    {
        const file = try storage.openFile("seg-0000000000000001.mf");
        defer storage.closeFile(file) catch @panic("close failed");
        try storage.writeAll(file, &.{0x70}, Record.write_size + Record.header_size);
    }
    try client.request(0, 0, 0, data.len);
    try client.result(5);
    var out: types.Block = undefined;
    try client.read(0, &out);
    try testing.expectEqualSlices(u8, data[0..block], &out);

    try fixture.server.shutdown();
    try fixture.node.shutdown();
    try testing.expectEqual(1, fixture.volume.manifest.record.generation.value);
    try testing.expectEqual(2, fixture.volume.frontiers().durable.value);
}
