const std = @import("std");
const types = @import("../engine/types.zig");
const Capacity = @import("../engine/capacity.zig");
const Volume = @import("../engine/volume.zig");
const Storage = @import("../engine/storage.zig");
const Crc = std.hash.crc.@"CRC-32/ISCSI";
const State = @This();

const path = "replica.mf";
const staging = "replica.tmp";
const Image = [48]u8;

epoch: types.WriteEpoch,
durable_seq: u64,
resync_in_progress: bool,

fn decode(bytes: *const Image, id: types.VolumeId) !State {
    if (!std.mem.eql(u8, bytes[0..4], "MFRS") or std.mem.readInt(u16, bytes[4..6], .little) != 1 or
        bytes[6] > 1 or bytes[7] != 0 or !std.mem.eql(u8, bytes[8..24], &id) or
        !std.mem.allEqual(u8, bytes[40..44], 0) or
        std.mem.readInt(u32, bytes[44..48], .little) != Crc.hash(bytes[0..44])) return error.Corrupt;

    const result: State = .{
        .epoch = .{ .value = std.mem.readInt(u64, bytes[24..32], .little) },
        .durable_seq = std.mem.readInt(u64, bytes[32..40], .little),
        .resync_in_progress = bytes[6] == 1,
    };
    if (result.epoch.value == 0 or (result.resync_in_progress and result.durable_seq != 0)) return error.Corrupt;
    return result;
}

fn read(storage: Storage, id: types.VolumeId) !?State {
    const file = storage.openFile(path) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };

    var bytes: Image = undefined;
    {
        errdefer storage.closeFile(file) catch {};
        if (try storage.fileSize(file) != bytes.len) return error.Corrupt;
        storage.readExact(file, &bytes, 0) catch |err| switch (err) {
            error.Truncated => return error.Corrupt,
            else => return err,
        };
    }
    try storage.closeFile(file);
    return try decode(&bytes, id);
}

pub fn present(volume: *const Volume) !bool {
    const storage = try volume.lab.lockedStorage();
    _ = storage.statPath(path) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

pub fn load(volume: *Volume) !State {
    const storage = try volume.lab.lockedStorage();
    const epoch = volume.writeEpoch();
    const saved = try read(storage, volume.lab.geometry.volume_id);
    if (saved) |state| {
        if (state.epoch.value > epoch.value) return error.Corrupt;
    }

    volume.lab.unlink(staging) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    try Storage.requireSync(storage.fsyncDir());
    if (volume.lab.geometry.capacity_bytes != 0) _ = try volume.capacityStatus();

    if (saved) |state| {
        if (state.epoch.value == epoch.value) return state;
    }
    return .{ .epoch = epoch, .durable_seq = 0, .resync_in_progress = volume.frontiers().durable.value != 0 or saved != null };
}

pub fn store(self: State, volume: *Volume) !void {
    const storage = try volume.lab.lockedStorage();
    var bytes: Image = @splat(0);
    @memcpy(bytes[0..4], "MFRS");
    std.mem.writeInt(u16, bytes[4..6], 1, .little);
    bytes[6] = @intFromBool(self.resync_in_progress);
    @memcpy(bytes[8..24], &volume.lab.geometry.volume_id);
    std.mem.writeInt(u64, bytes[24..32], self.epoch.value, .little);
    std.mem.writeInt(u64, bytes[32..40], self.durable_seq, .little);
    std.mem.writeInt(u32, bytes[44..48], Crc.hash(bytes[0..44]), .little);

    var charge_on_rename: ?*u64 = null;
    if (volume.lab.geometry.capacity_bytes != 0) {
        const status = Capacity.limits(volume.lab.geometry, volume.used_bytes);
        try status.admit(bytes.len, .maintenance);
        if (storage.statPath(path)) |_| {} else |err| switch (err) {
            error.FileNotFound => charge_on_rename = &volume.used_bytes,
            else => return err,
        }
    }

    errdefer volume.state = .recovery_required;
    try storage.publishFile(staging, path, &bytes, charge_on_rename);
}

pub fn promote(volume: *Volume, epoch: types.WriteEpoch) !void {
    const storage = try volume.lab.lockedStorage();
    const current = volume.writeEpoch();
    if (epoch.value == 0 or current.value > epoch.value) return error.StaleEpoch;
    if (current.value < epoch.value and current.value + 1 != epoch.value) return error.ResyncRequired;

    if (try read(storage, volume.lab.geometry.volume_id)) |marker| {
        if (marker.resync_in_progress or marker.epoch.value != epoch.value - 1) return error.ResyncRequired;
    } else if (current.value != epoch.value) {
        return error.ResyncRequired;
    }

    try volume.adoptEpoch(epoch);
    errdefer volume.state = .recovery_required;
    volume.lab.unlink(path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    try Storage.requireSync(storage.fsyncDir());
    if (volume.lab.geometry.capacity_bytes != 0) _ = try volume.capacityStatus();
}
