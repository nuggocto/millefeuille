const std = @import("std");
const R2 = @import("r2.zig");
const CfR2Store = @import("cf_r2.zig");
const Drill = @import("r2_workload.zig");

const usage =
    \\millefeuille-r2-drill --cf-bucket NAME --prefix PREFIX [--cf-bin PATH]
    \\millefeuille-r2-drill --s3-endpoint URL --bucket NAME --prefix PREFIX
    \\S3 reads R2_ACCESS_KEY_ID and R2_SECRET_ACCESS_KEY. R2_SESSION_TOKEN and R2_REGION are optional.
    \\
;

const Options = struct {
    cf_bucket: ?[]const u8 = null,
    cf_bin: ?[]const u8 = null,
    endpoint: ?[]const u8 = null,
    bucket: ?[]const u8 = null,
    prefix: []const u8 = "",

    fn parse(args: []const [:0]const u8) !Options {
        var options: Options = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 2) {
            if (i + 1 == args.len) return error.MissingValue;
            const key = args[i];
            const value = args[i + 1];
            if (value.len == 0) return error.MissingValue;
            if (std.mem.eql(u8, key, "--cf-bucket")) {
                options.cf_bucket = value;
            } else if (std.mem.eql(u8, key, "--cf-bin")) {
                options.cf_bin = value;
            } else if (std.mem.eql(u8, key, "--s3-endpoint")) {
                options.endpoint = value;
            } else if (std.mem.eql(u8, key, "--bucket")) {
                options.bucket = value;
            } else if (std.mem.eql(u8, key, "--prefix")) {
                options.prefix = value;
            } else return error.UnknownOption;
        }

        if (options.prefix.len == 0) return error.MissingPrefix;
        if (options.cf_bucket != null) {
            if (options.endpoint != null or options.bucket != null) return error.ConflictingBackends;
        } else if (options.endpoint == null or options.bucket == null or options.cf_bin != null) {
            return error.InvalidBackend;
        }
        return options;
    }
};

fn execute(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, backend: anytype) !void {
    var report: Drill.Report = .{};
    defer {
        const stats = backend.stats;
        std.debug.print("uploaded={d} deleted={d} cleanup_failures={d}\nputs={d} gets={d} heads={d} deletes={d} bytes_uploaded={d} bytes_downloaded={d}\n", .{
            report.uploaded, report.deleted,       report.cleanup_failures,
            stats.puts,      stats.gets,           stats.heads,
            stats.deletes,   stats.bytes_uploaded, stats.bytes_downloaded,
        });
    }
    try Drill.run(allocator, io, dir, backend.store(), &report);
    std.debug.print("Verified live image, snapshot IDs 1 and 3, epoch 3 and rejection of incomplete and corrupt backups.\n", .{});
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        std.debug.print("{s}", .{usage});
        return;
    }
    const options = Options.parse(args[1..]) catch |err| {
        std.debug.print("{s}", .{usage});
        return err;
    };

    const namespace = try R2.Namespace.init(options.cf_bucket orelse options.bucket.?, options.prefix);
    var nonce: [16]u8 = undefined;
    try init.io.randomSecure(&nonce);
    const name = try std.fmt.allocPrint(arena, "millefeuille-r2-{s}", .{std.fmt.bytesToHex(nonce, .lower)});
    const prefix = try std.mem.concat(arena, u8, &.{ namespace.prefix, "/", name });
    const temp = try std.Io.Dir.openDirAbsolute(init.io, "/tmp", .{});
    defer temp.close(init.io);
    try temp.createDir(init.io, name, .fromMode(0o700));
    defer temp.deleteTree(init.io, name) catch |err| std.debug.print("Temporary directory cleanup failed ({t})\n", .{err});
    const dir = try temp.openDir(init.io, name, .{ .iterate = true });
    defer dir.close(init.io);

    std.debug.print("Drill prefix {s}/{s}/\n", .{ namespace.bucket, prefix });
    if (options.cf_bucket) |bucket| {
        var backend = try CfR2Store.init(.{
            .allocator = init.gpa,
            .io = init.io,
            .bucket = bucket,
            .prefix = prefix,
            .cf_bin = options.cf_bin orelse "cf",
            .scratch_dir = dir,
        });
        return execute(init.gpa, init.io, dir, &backend);
    }

    const env = init.environ_map;
    var backend = try R2.S3Store.init(.{
        .allocator = init.gpa,
        .io = init.io,
        .endpoint = options.endpoint.?,
        .bucket = options.bucket.?,
        .prefix = prefix,
        .access_key_id = env.get("R2_ACCESS_KEY_ID") orelse return error.MissingAccessKey,
        .secret_access_key = env.get("R2_SECRET_ACCESS_KEY") orelse return error.MissingSecretKey,
        .session_token = env.get("R2_SESSION_TOKEN"),
        .region = env.get("R2_REGION") orelse "auto",
    });
    defer backend.deinit();
    try execute(init.gpa, init.io, dir, &backend);
}
