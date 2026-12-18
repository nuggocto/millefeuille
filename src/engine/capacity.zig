const std = @import("std");
const Lab = @import("lab.zig");
const Record = @import("record.zig");
const Storage = @import("storage.zig");
const Manifest = @import("manifest.zig");
const Checkpoint = @import("checkpoint.zig");
const types = @import("types.zig");

pub const CapacityStatus = struct {
    used_bytes: u64 = 0,
    segment_bytes: u64 = 0,
    metadata_bytes: u64 = 0,
    temp_bytes: u64 = 0,

    capacity_bytes: u64,
    reserve_bytes: u64,
    low_space_bytes: u64,
    hard_refusal_bytes: u64,
    pressure: enum { normal, low_space, hard_refusal } = .normal,

    pub fn admit(self: CapacityStatus, growth: u64, mode: enum { client, maintenance }) !void {
        if (self.capacity_bytes == 0) return;
        const limit = if (mode == .client) self.hard_refusal_bytes else self.capacity_bytes;
        if (growth > limit -| self.used_bytes) return error.NoSpaceLeft;
    }
};

pub fn maxCheckpointBytes(geometry: Lab.Geometry) u64 {
    return Checkpoint.checkpointBytes(geometry.block_count, types.max_snapshots);
}

pub fn reserveBytes(geometry: Lab.Geometry) u64 {
    return 2 *| (geometry.segment_max_bytes +| maxCheckpointBytes(geometry));
}

pub const initial_bytes = Lab.marker_size + Manifest.slot_size * Manifest.slot_count;

pub fn minRequiredCapacity(geometry: Lab.Geometry) u64 {
    return reserveBytes(geometry) +| (initial_bytes + Record.write_size);
}

fn percent(value: u64, comptime rate: u64) u64 {
    return @intCast(@as(u128, value) * rate / 100);
}

pub fn limits(geometry: Lab.Geometry, used_bytes: u64) CapacityStatus {
    const capacity = geometry.capacity_bytes;
    const reserve = reserveBytes(geometry);
    const client_limit = capacity -| reserve;
    const low_space = @min(percent(capacity, 80), client_limit);
    const hard_refusal = @min(percent(capacity, 90), client_limit);

    var result: CapacityStatus = .{
        .used_bytes = used_bytes,
        .capacity_bytes = capacity,
        .reserve_bytes = reserve,
        .low_space_bytes = low_space,
        .hard_refusal_bytes = hard_refusal,
    };

    if (capacity != 0) {
        if (used_bytes >= hard_refusal) {
            result.pressure = .hard_refusal;
        } else if (used_bytes >= low_space) {
            result.pressure = .low_space;
        }
    }

    return result;
}

pub fn status(allocator: std.mem.Allocator, lab: *const Lab) !CapacityStatus {
    const storage = try lab.lockedStorage();
    var result = limits(lab.geometry, 0);
    const names = try storage.listDir(allocator);
    defer allocator.free(names);
    for (names) |*name| {
        const path = name.slice();
        const stat = try storage.statPath(path);
        if (stat.kind != .regular) continue;

        result.used_bytes = std.math.add(u64, result.used_bytes, stat.size) catch return error.FileTooBig;
        if (Storage.parseNumberedName("seg", path) != null) {
            result.segment_bytes += stat.size;
        } else if (Storage.parseNumberedName("chk", path) != null or
            Storage.parseNumberedName("snp", path) != null or
            std.mem.eql(u8, path, "volume.mf") or std.mem.eql(u8, path, "lock.mf") or
            std.mem.eql(u8, path, "manifest.mf") or std.mem.eql(u8, path, "replica.mf"))
        {
            result.metadata_bytes += stat.size;
        } else {
            result.temp_bytes += stat.size;
        }
    }

    if (result.capacity_bytes != 0) {
        if (result.used_bytes >= result.hard_refusal_bytes) {
            result.pressure = .hard_refusal;
        } else if (result.used_bytes >= result.low_space_bytes) {
            result.pressure = .low_space;
        }
    }
    return result;
}
