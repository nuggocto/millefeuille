pub const BlockTree = @import("remote/block_tree.zig");
pub const Remote = @import("remote/volume.zig");
pub const RemoteStore = @import("remote/remote_store.zig");
pub const RemoteFormat = @import("remote/format.zig");
pub const MockRemoteStore = RemoteStore.MockRemoteStore;

pub const R2 = @import("backup/r2.zig");
pub const ObjectStore = @import("backup/object_store.zig");
pub const LocalObjectStore = ObjectStore.LocalObjectStore;
pub const Backup = @import("backup/backup.zig");

pub const Migration = @import("replication/migration.zig");
pub const ReplTransport = @import("replication/repl_transport.zig");
pub const Replication = @import("replication/replication.zig");
pub const Authority = @import("replication/authority.zig");

pub const Nbd = @import("node/nbd.zig");
pub const Protocol = @import("node/protocol.zig");
pub const Node = @import("node/node.zig");
pub const NodeClient = @import("node/node_client.zig");

pub const Capacity = @import("engine/capacity.zig");
pub const Volume = @import("engine/volume.zig");
pub const Checkpoint = @import("engine/checkpoint.zig");
pub const Segment = @import("engine/segment.zig");
pub const BlockMap = @import("engine/block_map.zig");
pub const CowMap = @import("engine/cow_map.zig");
pub const Lab = @import("engine/lab.zig");
pub const Record = @import("engine/record.zig");
pub const types = @import("engine/types.zig");
pub const Reference = @import("engine/reference.zig");
pub const Storage = @import("engine/storage.zig");
pub const PosixStorage = @import("engine/storage_posix.zig");
pub const SimStorage = @import("engine/storage_sim.zig");
pub const Manifest = @import("engine/manifest.zig");

test {
    @import("std").testing.refAllDecls(@This());
    _ = R2.SigV4;
    _ = @import("remote/remote_test.zig");
    _ = @import("backup/r2_test.zig");
    _ = @import("backup/backup_test.zig");
    _ = @import("replication/migration_test.zig");
    _ = @import("engine/dst.zig");
    _ = @import("replication/repl_dst.zig");
    _ = @import("node/node_test.zig");
    _ = @import("node/nbd_test.zig");
    _ = @import("node/interop_test.zig");
    _ = @import("engine/maintenance_test.zig");
}
