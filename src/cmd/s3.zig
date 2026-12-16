const std = @import("std");
const R2 = @import("millefeuille").R2;
const S3 = @This();

endpoint: ?[]const u8 = null,
bucket: ?[]const u8 = null,
prefix: ?[]const u8 = null,

pub fn set(self: *S3, key: []const u8, value: []const u8) !void {
    if (std.mem.eql(u8, key, "--s3-endpoint")) {
        self.endpoint = value;
    } else if (std.mem.eql(u8, key, "--bucket")) {
        self.bucket = value;
    } else if (std.mem.eql(u8, key, "--prefix")) {
        self.prefix = value;
    } else return error.UnknownOption;
}

pub fn open(
    self: S3,
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    prefix: []const u8,
    timeout_ms: ?u32,
) !R2.S3Store {
    return R2.S3Store.init(.{
        .allocator = allocator,
        .io = io,
        .endpoint = self.endpoint.?,
        .bucket = self.bucket.?,
        .prefix = prefix,
        .access_key_id = env.get("R2_ACCESS_KEY_ID") orelse return error.MissingAccessKey,
        .secret_access_key = env.get("R2_SECRET_ACCESS_KEY") orelse return error.MissingSecretKey,
        .session_token = env.get("R2_SESSION_TOKEN"),
        .region = env.get("R2_REGION") orelse "auto",
        .timeout_ms = timeout_ms,
    });
}
