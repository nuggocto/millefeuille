const std = @import("std");
const R2 = @import("r2.zig");
const ObjectStore = @import("object_store.zig");
const Allocator = std.mem.Allocator;
const CfR2Store = @This();

pub const Config = struct {
    allocator: Allocator,
    io: std.Io,
    bucket: []const u8,
    prefix: []const u8 = "",
    cf_bin: []const u8 = "cf",
    scratch_dir: std.Io.Dir,
};

config: Config,
namespace: R2.Namespace,
stats: R2.Stats = .{},

pub fn init(config: Config) !CfR2Store {
    return .{ .config = config, .namespace = try R2.Namespace.init(config.bucket, config.prefix) };
}

pub fn store(self: *CfR2Store) ObjectStore {
    return .{
        .context = self,
        .vtable = &.{ .put = put, .get = get, .exists = exists, .delete = delete },
    };
}

fn from(ctx: *anyopaque) *CfR2Store {
    return @ptrCast(@alignCast(ctx));
}

fn fullKey(self: *const CfR2Store, key: []const u8) ![]u8 {
    if (self.namespace.prefix.len == 0 and std.mem.startsWith(u8, key, "-")) return error.InvalidKey;
    return self.namespace.fullKey(self.config.allocator, key);
}

fn invoke(self: *CfR2Store, allocator: Allocator, argv: []const []const u8) ![]u8 {
    const result = try std.process.run(allocator, self.config.io, .{ .argv = argv });
    defer allocator.free(result.stderr);
    errdefer allocator.free(result.stdout);
    if (result.term != .exited or result.term.exited != 0) {
        var words = std.mem.tokenizeAny(u8, result.stderr, " \n\r\t[]():,");
        while (words.next()) |word| {
            if (std.mem.eql(u8, word, "404")) return error.ObjectNotFound;
        }
        if (std.ascii.findIgnoreCase(result.stderr, "not found") != null or
            std.ascii.findIgnoreCase(result.stderr, "does not exist") != null or
            std.ascii.findIgnoreCase(result.stderr, "NoSuchKey") != null) return error.ObjectNotFound;
        return error.CfCommandFailed;
    }
    return result.stdout;
}

fn listed(self: *CfR2Store, full: []const u8) !bool {
    const config = self.config;
    const allocator = config.allocator;
    self.stats.heads += 1;
    const output = try self.invoke(allocator, &.{
        config.cf_bin, "r2", "objects", "list", "--bucket-name", config.bucket, "--prefix", full, "-q",
    });
    defer allocator.free(output);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, output, .{});
    defer parsed.deinit();
    const entries = switch (parsed.value) {
        .array => parsed.value,
        .object => |obj| obj.get("objects") orelse return error.InvalidListing,
        else => return error.InvalidListing,
    };
    if (entries != .array) return error.InvalidListing;
    for (entries.array.items) |entry| {
        if (entry != .object) return error.InvalidListing;
        const key = entry.object.get("key") orelse return error.InvalidListing;
        if (key != .string) return error.InvalidListing;
        if (std.mem.eql(u8, key.string, full)) return true;
    }
    return false;
}

fn exists(ctx: *anyopaque, key: []const u8) !bool {
    const self = from(ctx);
    const full = try self.fullKey(key);
    defer self.config.allocator.free(full);
    return self.listed(full);
}

fn put(ctx: *anyopaque, key: []const u8, data: []const u8) !void {
    const self = from(ctx);
    const config = self.config;
    const allocator = config.allocator;
    const full = try self.fullKey(key);
    defer allocator.free(full);
    if (try self.listed(full)) return error.ObjectAlreadyExists;

    var nonce: [16]u8 = undefined;
    try config.io.randomSecure(&nonce);
    const name = std.fmt.bytesToHex(nonce, .lower);
    const file = try config.scratch_dir.createFile(config.io, &name, .{
        .exclusive = true,
        .permissions = .fromMode(0o600),
    });
    defer config.scratch_dir.deleteFile(config.io, &name) catch {};
    {
        defer file.close(config.io);
        try file.writeStreamingAll(config.io, data);
    }
    const path = try config.scratch_dir.realPathFileAlloc(config.io, &name, allocator);
    defer allocator.free(path);

    self.stats.puts += 1;
    const output = try self.invoke(allocator, &.{
        config.cf_bin, "r2", "objects", "put", full, "--bucket-name", config.bucket, "--file", path, "-q",
    });
    allocator.free(output);
    self.stats.bytes_uploaded += data.len;
}

fn get(ctx: *anyopaque, allocator: Allocator, key: []const u8) ![]u8 {
    const self = from(ctx);
    const full = try self.fullKey(key);
    defer self.config.allocator.free(full);

    self.stats.gets += 1;
    const bytes = try self.invoke(allocator, &.{
        self.config.cf_bin, "r2", "objects", "get", full, "--bucket-name", self.config.bucket, "-q",
    });
    self.stats.bytes_downloaded += bytes.len;
    return bytes;
}

fn delete(ctx: *anyopaque, key: []const u8) !void {
    const self = from(ctx);
    const full = try self.fullKey(key);
    defer self.config.allocator.free(full);

    self.stats.deletes += 1;
    const output = self.invoke(self.config.allocator, &.{
        self.config.cf_bin, "r2", "objects", "delete", full, "--bucket-name", self.config.bucket, "-f", "-q",
    }) catch |err| switch (err) {
        error.ObjectNotFound => return,
        else => return err,
    };
    self.config.allocator.free(output);
}
