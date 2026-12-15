const std = @import("std");
const mf = @import("millefeuille");
const Store = mf.RemoteStore;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const DrillStore = @This();

inner: Store,
delay_ms: u32,
allocator: Allocator,
keys: std.StringHashMapUnmanaged(void) = .empty,
mutex: Io.Mutex = .init,

pub fn store(self: *DrillStore) Store {
    return .{
        .context = self,
        .io = self.inner.io,
        .vtable = &.{ .putConditional = put, .getWithEtag = get, .delete = remove },
    };
}

fn delay(self: *DrillStore) !void {
    if (self.delay_ms != 0) try Io.sleep(self.inner.io, .fromMilliseconds(self.delay_ms), .awake);
}

fn track(self: *DrillStore, key: []const u8) !void {
    self.mutex.lockUncancelable(self.inner.io);
    defer self.mutex.unlock(self.inner.io);

    if (self.keys.contains(key)) return;
    const copy = try self.allocator.dupe(u8, key);
    errdefer self.allocator.free(copy);
    try self.keys.put(self.allocator, copy, {});
}

fn put(ctx: *anyopaque, allocator: Allocator, key: []const u8, data: []const u8, condition: mf.R2.Condition) ![]u8 {
    const self: *DrillStore = @ptrCast(@alignCast(ctx));
    try self.delay();
    try self.track(key);
    return self.inner.putConditional(allocator, key, data, condition);
}

fn get(ctx: *anyopaque, allocator: Allocator, key: []const u8) !Store.Object {
    const self: *DrillStore = @ptrCast(@alignCast(ctx));
    try self.delay();
    return self.inner.getWithEtag(allocator, key);
}

fn remove(ctx: *anyopaque, key: []const u8) !void {
    const self: *DrillStore = @ptrCast(@alignCast(ctx));
    try self.delay();
    try self.inner.delete(key);

    self.mutex.lockUncancelable(self.inner.io);
    defer self.mutex.unlock(self.inner.io);
    if (self.keys.fetchRemove(key)) |entry| self.allocator.free(entry.key);
}

pub fn finish(self: *DrillStore, keep: bool) !void {
    defer self.keys.deinit(self.allocator);
    var failures: usize = 0;
    var keys = self.keys.keyIterator();
    while (keys.next()) |key| {
        defer self.allocator.free(key.*);
        if (!keep) self.inner.delete(key.*) catch |err| {
            std.debug.print("cleanup failed for {s} ({t})\n", .{ key.*, err });
            failures += 1;
        };
    }
    if (failures != 0) return error.CleanupFailed;
}
