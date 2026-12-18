const std = @import("std");
const Io = std.Io;
const types = @import("../engine/types.zig");
const Capacity = @import("../engine/capacity.zig");
const Volume = @import("../engine/volume.zig");
const Protocol = @import("protocol.zig");
const Socket = @import("unix_socket.zig");
const Node = @This();

pub const Config = struct {
    socket_path: ?[]const u8 = null,
    max_in_flight: u32 = 32,
    max_connections: u16 = 8,
};

const Slot = struct {
    state: enum { free, pending, abandoned, completed } = .free,
    ready: Io.Condition = .init,
    operation: Protocol.Operation = undefined,
    result: anyerror!Protocol.Result = undefined,
};

const Connection = struct {
    node: *Node,
    thread: ?std.Thread = null,
    ready: Io.Condition = .init,
    fd: ?Socket.File = null,

    fn run(self: *Connection) void {
        const node = self.node;
        node.mutex.lockUncancelable(node.io);
        defer node.mutex.unlock(node.io);

        while (true) {
            while (self.fd == null and !node.stopping.isSet()) self.ready.waitUncancelable(node.io, &node.mutex);
            const fd = self.fd orelse return;
            node.mutex.unlock(node.io);

            self.serve(fd) catch {};
            node.mutex.lockUncancelable(node.io);
            Socket.close(fd);
            self.fd = null;
        }
    }

    fn serve(self: *Connection, fd: Socket.File) !void {
        var buffer: Protocol.Buffer = undefined;
        while (!self.node.stopping.isSet()) {
            const bytes = try Socket.receiveFrame(fd, &buffer, .request, null);
            const request = try Protocol.decodeRequest(bytes);
            var response: Protocol.Response = .{ .request_id = request.request_id };
            if (self.node.submit(request.operation, null)) |result| {
                response.result = result;
            } else |err| {
                response.code = Protocol.Code.fromError(err);
            }

            try Socket.sendAll(fd, Protocol.encodeResponse(&buffer, &response), .{ .stop_fd = self.node.stop_fd });
        }
    }
};

allocator: std.mem.Allocator,
io: Io,
volume: *Volume,

mutex: Io.Mutex = .init,
work: Io.Condition = .init,
drained: Io.Condition = .init,
slots: []Slot,
ring: []*Slot,
head: usize = 0,
queued: usize = 0,
used: u32 = 0,

stopping: Io.Event = .unset,
join_mutex: Io.Mutex = .init,
executor: ?std.Thread = null,
listener: ?Socket.Listener = null,
stop_fd: ?Socket.File = null,
accept_thread: ?std.Thread = null,
connections: []Connection,

pub fn init(allocator: std.mem.Allocator, io: Io, volume: *Volume, config: Config) !*Node {
    if (config.max_in_flight == 0 or (config.socket_path != null and config.max_connections == 0))
        return error.InvalidConfig;

    const self = try allocator.create(Node);
    errdefer allocator.destroy(self);
    const slots = try allocator.alloc(Slot, config.max_in_flight);
    errdefer allocator.free(slots);
    @memset(slots, .{});

    const ring = try allocator.alloc(*Slot, config.max_in_flight);
    errdefer allocator.free(ring);
    const connections = try allocator.alloc(Connection, if (config.socket_path != null) config.max_connections else 0);
    errdefer allocator.free(connections);
    @memset(connections, .{ .node = self });

    const stop_fd: ?Socket.File = if (config.socket_path != null) try Socket.createStopEvent() else null;
    errdefer if (stop_fd) |fd| Socket.close(fd);

    self.* = .{
        .allocator = allocator,
        .io = io,
        .volume = volume,
        .slots = slots,
        .ring = ring,
        .stop_fd = stop_fd,
        .connections = connections,
    };
    errdefer self.shutdown() catch {};

    if (config.socket_path) |path| self.listener = try Socket.Listener.listen(path, config.max_connections);
    self.executor = try std.Thread.spawn(.{}, executeLoop, .{self});
    for (connections) |*connection| {
        connection.thread = try std.Thread.spawn(.{}, Connection.run, .{connection});
    }
    if (self.listener != null) self.accept_thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
    return self;
}

fn acceptLoop(self: *Node) void {
    while (!self.stopping.isSet()) {
        const fd = self.listener.?.accept() catch |err| switch (err) {
            error.TransientAcceptFailed => {
                Socket.sleepMs(50);
                continue;
            },
            else => {
                self.initiateShutdown();
                return;
            },
        };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.stopping.isSet()) {
            Socket.close(fd);
            return;
        }

        for (self.connections) |*connection| {
            if (connection.fd != null) continue;
            connection.fd = fd;
            connection.ready.signal(self.io);
            break;
        } else Socket.close(fd);
    }
}

fn stopLocked(self: *Node) void {
    if (self.stopping.isSet()) return;

    self.stopping.set(self.io);
    if (self.listener) |listener| Socket.stopReading(listener.fd);
    for (self.connections) |*connection| {
        if (connection.fd) |fd| Socket.stopReading(fd);
        connection.ready.signal(self.io);
    }
    if (self.stop_fd) |fd| Socket.signalStopEvent(fd);
    self.work.signal(self.io);
}

pub fn initiateShutdown(self: *Node) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.stopLocked();
}

pub fn waitForShutdown(self: *Node) void {
    self.stopping.waitUncancelable(self.io);
}

pub fn waitIdle(self: *Node) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    while (self.used != 0) self.drained.waitUncancelable(self.io, &self.mutex);
}

pub fn shutdown(self: *Node) !void {
    self.join_mutex.lockUncancelable(self.io);
    defer self.join_mutex.unlock(self.io);
    self.initiateShutdown();

    if (self.accept_thread) |thread| {
        thread.join();
        self.accept_thread = null;
    }
    for (self.connections) |*connection| {
        if (connection.thread) |thread| {
            thread.join();
            connection.thread = null;
        }
    }
    if (self.executor) |thread| {
        thread.join();
        self.executor = null;
    }

    self.waitIdle();
    if (self.listener) |listener| {
        self.listener = null;
        try listener.deinit();
    }
}

pub fn deinit(self: *Node) !void {
    defer self.allocator.destroy(self);
    defer self.allocator.free(self.slots);
    defer self.allocator.free(self.ring);
    defer self.allocator.free(self.connections);
    defer if (self.stop_fd) |fd| Socket.close(fd);
    try self.shutdown();
}

fn release(self: *Node, slot: *Slot) void {
    slot.state = .free;
    self.used -= 1;
    if (self.used == 0) self.drained.broadcast(self.io);
}

pub fn submit(self: *Node, operation: Protocol.Operation, timeout_ns: ?u64) !Protocol.Result {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.stopping.isSet()) return error.ShuttingDown;
    if (operation == .shutdown) {
        self.stopLocked();
        return .empty;
    }

    const slot = for (self.slots) |*item| {
        if (item.state == .free) break item;
    } else return error.QueueFull;

    slot.operation = operation;
    slot.state = .pending;
    self.used += 1;
    self.ring[(self.head + self.queued) % self.ring.len] = slot;
    self.queued += 1;
    self.work.signal(self.io);

    if (timeout_ns) |ns| {
        const timeout: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromNanoseconds(ns) } };
        const deadline = timeout.toDeadline(self.io);
        while (slot.state == .pending) {
            slot.ready.waitTimeout(self.io, &self.mutex, deadline) catch {
                if (slot.state == .completed) break;
                slot.state = .abandoned;
                return error.OutcomeUnknown;
            };
        }
    } else {
        while (slot.state == .pending) slot.ready.waitUncancelable(self.io, &self.mutex);
    }

    defer self.release(slot);
    return slot.result;
}

fn executeLoop(self: *Node) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    while (true) {
        while (self.queued == 0 and !self.stopping.isSet()) self.work.waitUncancelable(self.io, &self.mutex);
        if (self.queued == 0) return;

        const slot = self.ring[self.head];
        self.head = (self.head + 1) % self.ring.len;
        self.queued -= 1;
        self.mutex.unlock(self.io);

        const result = self.execute(&slot.operation);

        self.mutex.lockUncancelable(self.io);
        if (slot.state == .abandoned) {
            self.release(slot);
        } else {
            slot.result = result;
            slot.state = .completed;
            slot.ready.signal(self.io);
        }
    }
}

fn execute(self: *Node, operation: *const Protocol.Operation) !Protocol.Result {
    const volume = self.volume;

    return switch (operation.*) {
        .read => |read| blk: {
            var data: types.Block = undefined;
            if (read.snapshot_id.value == 0) {
                try volume.read(read.block_id, &data);
            } else {
                try volume.readSnapshot(read.snapshot_id, read.block_id, &data);
            }
            break :blk .{ .block = data };
        },

        .write => |*write| .{ .sequence = try volume.write(write.block_id, &write.data) },
        .fua_write => |*write| .{ .sequence = try volume.fuaWrite(write.block_id, &write.data) },
        .flush => .{ .sequence = try volume.flush() },
        .discard => |id| .{ .sequence = try volume.discard(id) },
        .create_snapshot => .{ .snapshot_id = try volume.createSnapshot() },

        .delete_snapshot => |id| blk: {
            try volume.deleteSnapshot(id);
            break :blk .empty;
        },

        .list_snapshots => blk: {
            var list: Protocol.SnapshotList = .{};
            list.count = @intCast((try volume.snapshotIds(&list.ids)).len);
            break :blk .{ .snapshots = list };
        },

        .status => .{ .status = try self.status() },
        .shutdown => unreachable,
    };
}

fn status(self: *Node) !Protocol.Status {
    const volume = self.volume;
    const capacity = if (volume.lab.geometry.capacity_bytes != 0)
        Capacity.limits(volume.lab.geometry, volume.used_bytes)
    else
        try volume.capacityStatus();
    const progress = volume.frontiers();
    const record = &volume.manifest.record;
    const job = if (volume.compaction) |*active| active else null;

    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return .{
        .block_count = volume.lab.geometry.block_count,
        .accepted_seq = progress.accepted.value,
        .os_written_seq = progress.os_written.value,
        .durable_seq = progress.durable.value,
        .snapshot_count = @intCast(volume.snapshotCount()),
        .used_bytes = capacity.used_bytes,
        .capacity_bytes = capacity.capacity_bytes,
        .reserve_bytes = capacity.reserve_bytes,
        .pressure = switch (capacity.pressure) {
            .normal => .normal,
            .low_space => .low_space,
            .hard_refusal => .hard_refusal,
        },
        .healthy = volume.state == .healthy,
        .in_flight = self.used - 1,
        .shutting_down = self.stopping.isSet(),

        .write_epoch = volume.writeEpoch().value,
        .checkpoint_id = record.checkpoint_id.value,
        .checkpoint_seq = record.checkpoint_seq.value,
        .first_segment_id = record.first_segment_id.value,
        .last_segment_id = volume.active.id.value,

        .compaction_active = job != null,
        .compaction_source_segment = if (job) |active| active.source.value else 0,
        .compaction_cursor = if (job) |active| std.math.cast(u32, active.cursor) orelse return error.Overflow else 0,
        .compaction_candidates = if (job) |active| std.math.cast(u32, active.candidates.len) orelse return error.Overflow else 0,
        .read_pins = std.math.cast(u32, volume.pins.active.items.len) orelse return error.Overflow,
    };
}
