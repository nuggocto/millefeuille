const std = @import("std");
const R2 = @import("../backup/r2.zig");
const Allocator = std.mem.Allocator;
const RemoteStore = @This();

pub const Object = R2.S3Store.Object;

pub const VTable = struct {
    putConditional: *const fn (*anyopaque, Allocator, []const u8, []const u8, R2.Condition) anyerror![]u8,
    getWithEtag: *const fn (*anyopaque, Allocator, []const u8) anyerror!Object,
    delete: *const fn (*anyopaque, []const u8) anyerror!void,
};

context: *anyopaque,
io: std.Io,
vtable: *const VTable,

pub fn putConditional(self: RemoteStore, allocator: Allocator, key: []const u8, data: []const u8, condition: R2.Condition) ![]u8 {
    return self.vtable.putConditional(self.context, allocator, key, data, condition);
}

pub fn getWithEtag(self: RemoteStore, allocator: Allocator, key: []const u8) !Object {
    return self.vtable.getWithEtag(self.context, allocator, key);
}

pub fn delete(self: RemoteStore, key: []const u8) !void {
    return self.vtable.delete(self.context, key);
}

pub const MockRemoteStore = struct {
    const Self = @This();

    pub const Stats = struct {
        puts: u64 = 0,
        gets: u64 = 0,
        deletes: u64 = 0,
        bytes_uploaded: u64 = 0,
        bytes_downloaded: u64 = 0,
        precondition_failures: u64 = 0,
        dropped_before: u64 = 0,
        dropped_after: u64 = 0,
        get_errors: u64 = 0,
    };

    pub const Fault = enum {
        drop_put_reply_after_commit,
        drop_put_reply_before_commit,
        fail_next_get,
    };

    pub const Hook = struct {
        context: *anyopaque,
        run: *const fn (*anyopaque) anyerror!void,
    };

    allocator: Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    objects: std.StringHashMapUnmanaged(Object) = .empty,
    version: u64 = 0,
    counters: Stats = .{},
    fault: ?Fault = null,
    fault_key: ?[]const u8 = null,
    before_head: ?Hook = null,
    before_base: ?Hook = null,

    pub fn init(allocator: Allocator, io: std.Io) Self {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn deinit(self: *Self) void {
        var it = self.objects.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(self.allocator);
        }
        self.objects.deinit(self.allocator);
    }

    pub fn store(self: *Self) RemoteStore {
        return .{
            .context = self,
            .io = self.io,
            .vtable = &.{ .putConditional = put, .getWithEtag = get, .delete = remove },
        };
    }

    pub fn stats(self: *Self) Stats {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        return self.counters;
    }

    pub fn count(self: *Self) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        return self.objects.count();
    }

    pub fn inject(self: *Self, fault: Fault, key: ?[]const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        self.fault = fault;
        self.fault_key = key;
    }

    fn consume(self: *Self, fault: Fault, key: []const u8) bool {
        if (self.fault != fault) return false;
        if (self.fault_key) |target| {
            if (!std.mem.eql(u8, target, key)) return false;
        }

        switch (fault) {
            .drop_put_reply_before_commit => self.counters.dropped_before += 1,
            .drop_put_reply_after_commit => self.counters.dropped_after += 1,
            .fail_next_get => self.counters.get_errors += 1,
        }
        self.fault = null;
        self.fault_key = null;
        return true;
    }

    pub fn beforeHeadCas(self: *Self, hook: Hook) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        self.before_head = hook;
    }

    pub fn beforeBasePut(self: *Self, hook: Hook) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        self.before_base = hook;
    }

    fn takeHook(self: *Self, slot: *?Hook) ?Hook {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const hook = slot.*;
        slot.* = null;
        return hook;
    }

    fn put(ctx: *anyopaque, allocator: Allocator, key: []const u8, data: []const u8, condition: R2.Condition) ![]u8 {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (condition == .if_match and std.mem.eql(u8, key, "head")) {
            if (self.takeHook(&self.before_head)) |hook| try hook.run(hook.context);
        } else if (std.mem.startsWith(u8, key, "base-")) {
            if (self.takeHook(&self.before_base)) |hook| try hook.run(hook.context);
        }

        const hash = R2.SigV4.shaHex(data);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        self.counters.puts += 1;
        self.counters.bytes_uploaded += data.len;
        const prior = self.objects.get(key);
        const matches = switch (condition) {
            .any => true,
            .if_absent => prior == null,
            .if_match => |etag| prior != null and std.mem.eql(u8, etag, prior.?.etag),
        };
        if (!matches) {
            self.counters.precondition_failures += 1;
            return if (condition == .if_absent) error.ObjectAlreadyExists else error.PreconditionFailed;
        }

        if (self.consume(.drop_put_reply_before_commit, key)) return error.OutcomeUnknown;

        const tag = try std.fmt.allocPrint(allocator, "\"{s}-{d}\"", .{ hash, self.version + 1 });
        errdefer allocator.free(tag);

        try self.persist(key, data, tag);
        self.version += 1;

        if (self.consume(.drop_put_reply_after_commit, key)) return error.OutcomeUnknown;
        return tag;
    }

    fn persist(self: *Self, key: []const u8, data: []const u8, tag: []const u8) !void {
        const bytes = try self.allocator.dupe(u8, data);
        errdefer self.allocator.free(bytes);
        const etag = try self.allocator.dupe(u8, tag);
        errdefer self.allocator.free(etag);

        const object = Object{ .data = bytes, .etag = etag };
        if (self.objects.getPtr(key)) |old| {
            old.deinit(self.allocator);
            old.* = object;
        } else {
            const name = try self.allocator.dupe(u8, key);
            errdefer self.allocator.free(name);

            try self.objects.put(self.allocator, name, object);
        }
    }

    fn get(ctx: *anyopaque, allocator: Allocator, key: []const u8) !Object {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        self.counters.gets += 1;
        if (self.consume(.fail_next_get, key)) return error.RequestTimeout;

        const object = self.objects.get(key) orelse return error.ObjectNotFound;
        const data = try allocator.dupe(u8, object.data);
        errdefer allocator.free(data);

        const etag = try allocator.dupe(u8, object.etag);
        self.counters.bytes_downloaded += data.len;
        return .{ .data = data, .etag = etag };
    }

    fn remove(ctx: *anyopaque, key: []const u8) !void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        self.counters.deletes += 1;
        if (self.objects.fetchRemove(key)) |entry| {
            self.allocator.free(entry.key);
            entry.value.deinit(self.allocator);
        }
    }
};
