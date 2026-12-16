const std = @import("std");
const testing = std.testing;
const Lab = @import("../engine/lab.zig");
const PosixStorage = @import("../engine/storage_posix.zig");
const Volume = @import("../engine/volume.zig");
const Node = @import("node.zig");
const Nbd = @import("nbd.zig");
const TestLab = @This();

const prefix = ".zig-cache/tmp/";
const dir_len = prefix.len + @sizeOf(@FieldType(testing.TmpDir, "sub_path"));

tmp: testing.TmpDir,
posix: PosixStorage,
node_path: [dir_len + "/node.sock".len]u8,
nbd_path: [dir_len + "/nbd.sock".len]u8,
entered: std.Io.Event = .unset,
released: std.Io.Event = .unset,

pub fn init() TestLab {
    const tmp = testing.tmpDir(.{ .iterate = true });
    const dir = prefix.* ++ tmp.sub_path;
    return .{
        .tmp = tmp,
        .posix = .{ .dir = tmp.dir },
        .node_path = dir ++ "/node.sock".*,
        .nbd_path = dir ++ "/nbd.sock".*,
    };
}

pub fn deinit(self: *TestLab) void {
    self.tmp.cleanup();
}

pub fn start(self: *TestLab, initial: ?Lab.Geometry, config: Node.Config) !*Node {
    const storage = self.posix.storage();
    const volume = if (initial) |geometry|
        try Volume.init(testing.allocator, storage, geometry)
    else
        try Volume.open(testing.allocator, storage);
    errdefer volume.close() catch @panic("volume close failed");

    return Node.init(testing.allocator, testing.io, volume, config);
}

pub fn stop(node: *Node) void {
    const volume = node.volume;
    node.deinit() catch @panic("node cleanup failed");
    volume.close() catch @panic("volume close failed");
}

pub fn startNbd(self: *TestLab, initial: ?Lab.Geometry, node_config: Node.Config, config: Nbd.Config) !*Nbd {
    const node = try self.start(initial, node_config);
    errdefer stop(node);
    return Nbd.init(testing.allocator, node, config);
}

pub fn stopNbd(server: *Nbd) void {
    const node = server.node;
    server.deinit() catch @panic("NBD cleanup failed");
    stop(node);
}

pub fn blockSync(self: *TestLab) void {
    self.posix.observe = observe;
}

fn observe(posix: *PosixStorage, _: std.os.linux.fd_t, event: PosixStorage.Event) error{InputOutput}!void {
    if (event != .before_sync) return;
    const self: *TestLab = @fieldParentPtr("posix", posix);
    self.entered.set(testing.io);
    self.released.waitUncancelable(testing.io);
}

pub fn waitForSync(self: *TestLab) !void {
    try self.entered.waitTimeout(testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
}

pub fn releaseSync(self: *TestLab) void {
    self.released.set(testing.io);
}
