# 0012. Pin backup images and publish verified restores last

## Capture one point in time

Serialize backup steps with volume operations. Before creating the
temporary snapshot, record the existing snapshot IDs and their high-water
mark. Clone the live and retained COW maps and acquire a read pin. The
clones preserve each block location across overwrites and snapshot
deletions. The pin keeps GC from reclaiming those segments.

Creating the baseline flushes and seals even a partially filled segment.
It consumes one snapshot slot and advances the source ID counter. Reject
a full catalog before flushing. Each step processes one block, one map
or the final manifest. Reuse one map buffer across images. A commit or
abort releases the pin and clones and deletes the temporary snapshot.
Snapshot deletion can flush writes made during the backup.

## Immutable objects

An object store supports put, get, exists and idempotent delete. The local
backend locks the `objects.mf` marker in a separate directory. It rejects
unsafe keys and overwrites. Sync and close `object.tmp`, rename it to
the final key, then sync the directory. Reopen validates and locks the
marker before removing abandoned staging data. Serialize store calls.

| Key | Contents |
|---|---|
| `obj-<hash>` | One nonzero 4 KiB block |
| `map-<hash>` | One image's ordered array of block digests |
| `bkp-<id>.mf` | Commit record for one backup |

Hashes are 64 lowercase hex digits of BLAKE3 over the full stored bytes.
IDs are positive 64-bit integers written as 16 lowercase hex digits.
Reuse existing block and map objects. An all-zero digest represents a
zero block. Publish the backup manifest only after every image is stored.
Uncommitted objects can be reused. Deleting shared objects can break
other backups.

Both formats use little-endian integers, an eight-byte magic, a 32-bit
version of 1 and a trailing CRC32C over all preceding bytes. A map
starts with `MILLEMAP`, followed by the version, a 64-bit block count
and one 32-byte digest per block in ascending order.

A `MILLEBKP` manifest stores the version, backup ID, 16-byte volume ID,
block count, segment size, capacity, epoch, source durable sequence and
last user snapshot ID. Numeric fields after the version are 64 bits.
The live logical digest and map digest precede a 32-bit snapshot count.
Each entry contains a 64-bit snapshot ID and both digests. IDs increase
strictly. The temporary baseline never enters this catalog.

## Restore into an empty directory

Check the manifest first. Replay retained images in ID order, then the
live image. Verify map size, hash and CRC, and verify the size, nonzero
content and hash of every referenced block. Write only changed blocks
and discard earlier data where the new image specifies zeroes. Compare
each reconstructed logical digest against the manifest.

Build the four-copy volume manifest under `restore.tmp`. Checkpoint the
exact snapshot high-water mark and adopt the saved epoch. Only then
rename the staged manifest to `manifest.mf` and sync the directory.
Until publication, ordinary volume open fails closed. A failure at the
last directory sync can leave a complete image with an uncertain reply.

The restored log has its own sequence and physical locations. The source
sequence identifies the backup point. Restoring a write epoch grants no
ownership. Check the authority before enabling a writer.
