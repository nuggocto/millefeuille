const std = @import("std");
const Args = @import("args");
const mf = @import("millefeuille");
const R2 = mf.R2;
const CfR2Store = mf.CfR2Store;
const Drill = R2.Drill;

const usage =
    \\millefeuille-r2-drill --cf-bucket NAME --prefix PREFIX [--cf-bin PATH]
    \\millefeuille-r2-drill --s3-endpoint URL --bucket NAME --prefix PREFIX
    \\S3 reads R2_ACCESS_KEY_ID and R2_SECRET_ACCESS_KEY. R2_SESSION_TOKEN and R2_REGION are optional.
    \\
;

const Options = struct {
    cf_bucket: ?[]const u8 = null,
    cf_bin: ?[]const u8 = null,
    s3: @import("s3.zig") = .{},

    fn parse(argv: []const [:0]const u8) !Options {
        var options: Options = .{};
        var args: Args = .{ .remaining = argv };
        while (args.next()) |key| {
            const value = try args.value(.nonempty);
            if (key.is("--cf-bucket")) {
                options.cf_bucket = value.text;
            } else if (key.is("--cf-bin")) {
                options.cf_bin = value.text;
            } else try options.s3.set(key.text, value.text);
        }

        if (options.s3.prefix == null) return error.MissingPrefix;
        if (options.cf_bucket != null) {
            if (options.s3.endpoint != null or options.s3.bucket != null) return error.ConflictingBackends;
        } else if (options.s3.endpoint == null or options.s3.bucket == null or options.cf_bin != null) {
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

    const namespace = try R2.Namespace.init(options.cf_bucket orelse options.s3.bucket.?, options.s3.prefix.?);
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

    var backend = try options.s3.open(init.gpa, init.io, init.environ_map, prefix, null);
    defer backend.deinit();
    try execute(init.gpa, init.io, dir, &backend);
}
