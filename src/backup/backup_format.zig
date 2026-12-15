const std = @import("std");
const types = @import("../engine/types.zig");
const Lab = @import("../engine/lab.zig");
const Storage = @import("../engine/storage.zig");
const Blake3 = std.crypto.hash.Blake3;
const Crc = std.hash.crc.@"CRC-32/ISCSI";

pub const BackupId = struct { value: u64 };
pub const Digest = [32]u8;
pub const zero: Digest = @splat(0);

pub fn hash(bytes: []const u8) Digest {
    var digest: Digest = undefined;
    Blake3.hash(bytes, &digest, .{});
    return digest;
}

pub fn objectKey(comptime prefix: *const [3]u8, digest: Digest) [68]u8 {
    return prefix.* ++ [_]u8{'-'} ++ std.fmt.bytesToHex(digest, .lower);
}

pub fn manifestKey(id: BackupId) [23:0]u8 {
    return Storage.numberedName("bkp", id.value);
}

fn put(out: *[8]u8, value: u64) void {
    std.mem.writeInt(u64, out, value, .little);
}

fn get(bytes: *const [8]u8) u64 {
    return std.mem.readInt(u64, bytes, .little);
}

fn header(bytes: []u8, magic: *const [8]u8) void {
    @memcpy(bytes[0..8], magic);
    std.mem.writeInt(u32, bytes[8..12], 1, .little);
}

pub fn checksum(bytes: []u8) void {
    const end = bytes.len - 4;
    std.mem.writeInt(u32, bytes[end..][0..4], Crc.hash(bytes[0..end]), .little);
}

fn verify(bytes: []const u8, magic: *const [8]u8) !void {
    const end = bytes.len - 4;
    if (!std.mem.eql(u8, bytes[0..8], magic) or std.mem.readInt(u32, bytes[8..12], .little) != 1 or
        std.mem.readInt(u32, bytes[end..][0..4], .little) != Crc.hash(bytes[0..end])) return error.CorruptBackup;
}

pub fn initMap(allocator: std.mem.Allocator, count: u64) ![]u8 {
    const bytes = try allocator.alloc(u8, 24 + count * 32);
    header(bytes, "MILLEMAP");
    put(bytes[12..20], count);
    return bytes;
}

pub fn verifyMap(bytes: []const u8, count: u64, digest: Digest) !void {
    if (bytes.len != 24 + count * 32 or get(bytes[12..20]) != count or
        !std.mem.eql(u8, &hash(bytes), &digest)) return error.CorruptBackup;
    try verify(bytes, "MILLEMAP");
}

pub fn entryOffset(block: u64) usize {
    return 20 + 32 * block;
}

pub const Image = struct {
    logical_digest: Digest,
    map_digest: Digest,

    fn encode(self: Image, dest: *[64]u8) void {
        @memcpy(dest[0..32], &self.logical_digest);
        @memcpy(dest[32..64], &self.map_digest);
    }

    fn decode(bytes: *const [64]u8) Image {
        return .{ .logical_digest = bytes[0..32].*, .map_digest = bytes[32..64].* };
    }
};

pub const Snapshot = struct {
    id: types.SnapshotId,
    image: Image,
};

pub const Manifest = struct {
    const header_size = 152;
    const stride = 72;
    pub const Buffer = [header_size + stride * types.max_snapshots + 4]u8;

    backup_id: BackupId,
    geometry: Lab.Geometry,
    write_epoch: types.WriteEpoch,
    durable_seq: types.Sequence,
    last_snapshot_id: types.SnapshotId,
    live: Image,
    snapshot_count: usize,
    snapshots: [types.max_snapshots]Snapshot = undefined,

    pub fn encode(self: *const Manifest, bytes: *Buffer) []const u8 {
        header(bytes, "MILLEBKP");
        put(bytes[12..20], self.backup_id.value);
        @memcpy(bytes[20..36], &self.geometry.volume_id);
        put(bytes[36..44], self.geometry.block_count);
        put(bytes[44..52], self.geometry.segment_max_bytes);
        put(bytes[52..60], self.geometry.capacity_bytes);
        put(bytes[60..68], self.write_epoch.value);
        put(bytes[68..76], self.durable_seq.value);
        put(bytes[76..84], self.last_snapshot_id.value);
        self.live.encode(bytes[84..148]);
        std.mem.writeInt(u32, bytes[148..152], @intCast(self.snapshot_count), .little);

        var cursor: usize = header_size;
        for (self.snapshots[0..self.snapshot_count]) |snapshot| {
            const dest = bytes[cursor..][0..stride];
            put(dest[0..8], snapshot.id.value);
            snapshot.image.encode(dest[8..72]);
            cursor += stride;
        }

        const result = bytes[0 .. cursor + 4];
        checksum(result);
        return result;
    }

    pub fn decode(bytes: []const u8, id: BackupId) !Manifest {
        if (bytes.len < header_size + 4 or bytes.len > @sizeOf(Buffer)) return error.CorruptBackup;
        try verify(bytes, "MILLEBKP");
        const count = std.mem.readInt(u32, bytes[148..152], .little);
        if (id.value == 0 or get(bytes[12..20]) != id.value or count > types.max_snapshots or
            bytes.len != header_size + stride * count + 4) return error.CorruptBackup;

        var result: Manifest = .{
            .backup_id = id,
            .geometry = .{
                .volume_id = bytes[20..36].*,
                .block_count = get(bytes[36..44]),
                .segment_max_bytes = get(bytes[44..52]),
                .capacity_bytes = get(bytes[52..60]),
            },
            .write_epoch = .{ .value = get(bytes[60..68]) },
            .durable_seq = .{ .value = get(bytes[68..76]) },
            .last_snapshot_id = .{ .value = get(bytes[76..84]) },
            .live = Image.decode(bytes[84..148]),
            .snapshot_count = count,
        };
        if (!result.geometry.valid()) return error.CorruptBackup;

        var previous: u64 = 0;
        for (result.snapshots[0..count], 0..) |*snapshot, index| {
            const entry = bytes[header_size + stride * index ..][0..stride];
            const value = get(entry[0..8]);
            if (value <= previous or value > result.last_snapshot_id.value) return error.CorruptBackup;

            snapshot.* = .{ .id = .{ .value = value }, .image = Image.decode(entry[8..72]) };
            previous = value;
        }
        return result;
    }
};
