const std = @import("std");
const Socket = @import("../node/unix_socket.zig");
const Wire = @import("repl_protocol.zig");
const Repl = @import("replication.zig");
const Message = Repl.Message;

fn receive(fd: Socket.File, buffer: *Wire.Buffer, deadline: ?u64) !Message {
    const header = buffer[0..Wire.header_size];
    try Socket.readExact(fd, header, deadline);
    const length = try Wire.frameSize(header);
    try Socket.readExact(fd, buffer[Wire.header_size..length], deadline);
    return Wire.decode(buffer[0..length]);
}

pub const Client = struct {
    fd: ?Socket.File,
    timeout_ns: u64 = 5 * std.time.ns_per_s,

    pub fn connect(path: []const u8) !Client {
        return .{ .fd = try Socket.connect(path) };
    }

    pub fn close(self: *Client) void {
        if (self.fd) |fd| Socket.close(fd);
        self.fd = null;
    }

    pub fn link(self: *Client) Repl.Link {
        return .{ .context = self, .exchange = exchange };
    }

    fn exchange(context: *anyopaque, request: *const Message) !Message {
        const self: *Client = @ptrCast(@alignCast(context));
        const fd = self.fd orelse return error.ConnectionClosed;
        errdefer self.close();
        var buffer: Wire.Buffer = undefined;
        const deadline = try Socket.now() +| self.timeout_ns;
        try Socket.sendAll(fd, try Wire.encode(&buffer, request), .{ .deadline = deadline });
        const reply = try receive(fd, &buffer, deadline);
        if (reply.isRequest()) return error.InvalidFrame;
        return reply;
    }
};

pub const Server = struct {
    io: ?std.Io = null,
    follower: ?*Repl.Follower = null,
    listener: ?Socket.Listener = null,
    stop_fd: ?Socket.File = null,
    mutex: std.Io.Mutex = .init,
    stopping: bool = false,
    active: ?Socket.File = null,
    thread: ?std.Thread = null,

    pub fn start(self: *Server, io: std.Io, follower: *Repl.Follower, path: []const u8) !void {
        if (self.thread != null) return error.AlreadyStarted;
        if (follower.serving) return error.TargetBusy;

        const stop_fd = try Socket.createStopEvent();
        errdefer Socket.close(stop_fd);
        const listener = try Socket.Listener.listen(path, 1);
        errdefer listener.deinit() catch {};

        self.* = .{
            .io = io,
            .follower = follower,
            .listener = listener,
            .stop_fd = stop_fd,
        };
        follower.serving = true;
        errdefer {
            follower.serving = false;
            self.* = .{};
        }
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    pub fn shutdown(self: *Server) !void {
        const thread = self.thread orelse return;
        const io = self.io.?;
        const listener = self.listener.?;
        const stop_fd = self.stop_fd.?;

        self.mutex.lockUncancelable(io);
        self.stopping = true;
        Socket.stopReading(listener.fd);
        if (self.active) |fd| Socket.stopReading(fd);
        Socket.signalStopEvent(stop_fd);
        self.mutex.unlock(io);

        thread.join();
        self.follower.?.serving = false;
        self.thread = null;
        self.listener = null;
        self.stop_fd = null;
        Socket.close(stop_fd);
        try listener.deinit();
    }

    fn run(self: *Server) void {
        const io = self.io.?;
        while (true) {
            const fd = self.listener.?.accept() catch |err| switch (err) {
                error.TransientAcceptFailed => {
                    Socket.sleepMs(50);
                    continue;
                },
                else => return,
            };
            self.mutex.lockUncancelable(io);
            if (self.stopping) {
                self.mutex.unlock(io);
                Socket.close(fd);
                return;
            }
            self.active = fd;
            self.mutex.unlock(io);

            self.serve(fd) catch {};
            self.mutex.lockUncancelable(io);
            self.active = null;
            Socket.close(fd);
            const stop = self.stopping;
            self.mutex.unlock(io);
            if (stop) return;
        }
    }

    fn serve(self: *Server, fd: Socket.File) !void {
        var buffer: Wire.Buffer = undefined;
        while (true) {
            const request = try receive(fd, &buffer, null);
            if (!request.isRequest()) return error.InvalidFrame;
            const reply = self.follower.?.handle(&request);
            try Socket.sendAll(fd, try Wire.encode(&buffer, &reply), .{ .stop_fd = self.stop_fd });
        }
    }
};

const testing = std.testing;
const allocator = testing.allocator;
const types = @import("../engine/types.zig");
const Lab = @import("../engine/lab.zig");
const Volume = @import("../engine/volume.zig");
const PosixStorage = @import("../engine/storage_posix.zig");
const Authority = @import("authority.zig");
const Reference = @import("../engine/reference.zig");

const geometry: Lab.Geometry = .{ .volume_id = @splat(21), .block_count = 8, .segment_max_bytes = 16384 };
const owner: types.NodeId = .{ .value = 1 };
const seven: types.BlockId = .{ .value = 7 };
const other: types.BlockId = .{ .value = 3 };
const a: types.Block = @splat('A');
const b: types.Block = @splat('B');

test "Unix replication separates receipt from durability, repairs reconnects and fences old writers" {
    var control_dir = testing.tmpDir(.{ .iterate = true });
    defer control_dir.cleanup();
    var source_dir = testing.tmpDir(.{ .iterate = true });
    defer source_dir.cleanup();
    var target_dir = testing.tmpDir(.{ .iterate = true });
    defer target_dir.cleanup();
    var control: PosixStorage = .{ .dir = control_dir.dir };
    var source: PosixStorage = .{ .dir = source_dir.dir };
    var target: PosixStorage = .{ .dir = target_dir.dir };
    var path_buf: [108]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/repl.sock", .{target_dir.sub_path});

    var authority = try Authority.init(allocator, control.storage());
    defer authority.close() catch @panic("close failed");
    const lease = try authority.acquire(geometry.volume_id, owner);
    var model = try Reference.init(allocator, geometry.block_count);
    defer model.deinit();

    {
        const local = try Volume.init(allocator, source.storage(), geometry);
        defer local.close() catch @panic("close failed");
        const remote = try Volume.init(allocator, target.storage(), geometry);
        defer remote.close() catch @panic("close failed");
        var follower = try Repl.Follower.open(remote);
        var server: Server = .{};
        try server.start(testing.io, &follower, path);
        defer server.shutdown() catch @panic("shutdown failed");
        var client = try Client.connect(path);
        defer client.close();
        var primary = try Repl.Primary.init(allocator, local, .{
            .owner = owner,
            .epoch = lease.epoch,
            .authority = &authority,
            .mode = .local,
            .max_gap_entries = 2,
            .link = client.link(),
        });
        defer primary.deinit();

        try testing.expectEqual(try model.write(7, &a), try primary.write(seven, &a));
        try testing.expectEqual(model.flush(), try primary.flush());
        try primary.ship();
        try testing.expectEqual(1, primary.frontiers().replica_received);
        try testing.expectEqual(0, primary.frontiers().replica_durable);
        try testing.expectEqual(1, primary.frontiers().effective_durable);
        try testing.expectEqual(1, try primary.syncReplica());
        try testing.expectEqual(try model.discard(7), try primary.discard(seven));
        try testing.expectEqual(try model.fuaWrite(3, &b), try primary.fuaWrite(other, &b));
        try primary.ship();
        try testing.expectEqual(1, primary.frontiers().replica_durable);

        primary.mode = .local_plus_one;
        try testing.expectEqual(3, try primary.flush());
        try testing.expectEqual(3, primary.frontiers().effective_durable);
        try server.shutdown();
        try testing.expectError(error.ReplicaUnavailable, primary.flush());
        try testing.expectError(error.ReplicaUnavailable, primary.fuaWrite(seven, &a));
        _ = try model.fuaWrite(7, &a);
        try testing.expectEqual(4, primary.frontiers().local_durable);
        try testing.expectEqual(3, primary.frontiers().effective_durable);

        try server.start(testing.io, &follower, path);
        client = try Client.connect(path);
        try testing.expectEqual(4, try primary.flush());
        try testing.expectEqual(1, primary.repairs);
        try testing.expectEqual(try model.discard(3), try primary.discard(other));
        try testing.expectEqual(try model.fuaWrite(7, &b), try primary.fuaWrite(seven, &b));
        try server.shutdown();
        client.close();

        primary.mode = .local;
        for (0..4) |_| {
            _ = try primary.write(seven, &a);
            _ = try model.write(7, &a);
        }
        try testing.expectEqual(model.flush(), try primary.flush());
        try server.start(testing.io, &follower, path);
        client = try Client.connect(path);
        primary.mode = .local_plus_one;
        try testing.expectEqual(10, try primary.flush());
        try testing.expectEqual(1, primary.resyncs);
        try testing.expectEqual(0, local.snapshotCount());
        try server.shutdown();
        try testing.expectError(error.FileNotFound, target.storage().statPath("repl.sock"));
        try testing.expectEqual(model.logicalDigest(), try local.logicalDigest());
        try testing.expectEqual(model.logicalDigest(), try follower.logicalDigest());
    }

    const local = try Volume.open(allocator, source.storage());
    defer local.close() catch @panic("close failed");
    const remote = try Volume.open(allocator, target.storage());
    var follower = try Repl.Follower.open(remote);
    try testing.expectEqual(model.durable_seq, local.frontiers().durable.value);
    try testing.expectEqual(model.durable_seq, follower.durable_seq);
    try testing.expectEqual(model.logicalDigest(), try local.logicalDigest());
    try testing.expectEqual(model.logicalDigest(), try follower.logicalDigest());
    try testing.expect(remote.frontiers().durable.value != follower.durable_seq);

    var stale = try Repl.Primary.init(allocator, local, .{ .owner = owner, .epoch = lease.epoch, .mode = .local_plus_one });
    defer stale.deinit();
    const higher = try authority.takeover(geometry.volume_id, owner, .{ .value = 2 });
    try remote.adoptEpoch(higher.epoch);
    try remote.close();

    const reopened = try Volume.open(allocator, target.storage());
    defer reopened.close() catch @panic("close failed");
    follower = try Repl.Follower.open(reopened);
    var server: Server = .{};
    try server.start(testing.io, &follower, path);
    defer server.shutdown() catch @panic("shutdown failed");
    var client = try Client.connect(path);
    defer client.close();
    stale.link = client.link();
    try testing.expectError(error.Fenced, stale.flush());
    try testing.expect(stale.fenced);
    try testing.expectError(error.Fenced, stale.write(other, &a));
    try server.shutdown();
    try testing.expectEqual(higher.epoch, reopened.writeEpoch());
    try testing.expectEqual(model.logicalDigest(), try reopened.logicalDigest());
}
