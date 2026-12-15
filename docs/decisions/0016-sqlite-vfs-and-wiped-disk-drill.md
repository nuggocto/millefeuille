# 0016. Publish SQLite files and their directory together

A restarted writer may have only the remote head and the objects it
references. SQLite needs its journal, file lengths and directory entries
to survive alongside the database pages. Use a separate SQLite VFS module
with one connection per remote volume. Keep the engine independent of
libc and SQLite. Zig 0.17.1 translates the system header at build time.

## Files on the volume

Reserve blocks starting at zero for a directory and an allocation table.
Round up to a whole number of 4096-byte blocks for the header, eight
entries, one u32 per volume block and a final CRC32C. This costs two blocks
on the default 1024-block volume. Encode integers in little-endian order.

- The header contains `MFSF`, u16 version 1, u16 slot count and u64 volume
  block count.
- Each entry contains a one-byte name length, a zero-padded 255-byte name
  and a u64 byte length. An empty name marks an unused slot.
- Immediately after each entry, store its physical block IDs in file
  order. The byte length determines the number of IDs. Zero the remaining
  metadata space and checksum everything before the final four bytes.

Only a volume at sequence zero starts with an empty directory. On recovery,
reject bad checksums, malformed entries, duplicate names, reserved or
out-of-range IDs and blocks claimed twice. Derive free space from the
verified mappings. Discard freed blocks and clear a shortened file's last
partial block so regrowth reads zeros.

A partial write reads and updates the affected block. A sync writes dirty
metadata and publishes it with all pending block changes through one
`Remote.flush()`. Rewriting the whole directory keeps recovery simple at
the cost of extra metadata traffic when files grow. The remote write
budget also covers metadata updates and discards. A failed sync or a
partially applied change stops publication through this handle. Abandon
it and recover from the authoritative head.

## SQLite commit boundaries

Use version 1 file methods, a 4096-byte sector and zero device capability
flags. Reject a second main database connection. Local lock state is
sufficient for one connection. Remote epochs fence stale publishers.

In DELETE mode with EXTRA sync, SQLite publishes the rollback journal
before changed database pages. A directory sync on journal deletion
publishes the deletion before COMMIT returns. A crash after the database
sync can leave changed pages and a hot journal together. SQLite rolls
those pages back on reopen. The recovery test interrupts head publication
for the deletion and checks both the failed COMMIT and the recovered rows.

SQLite 3.55.0 issued two journal syncs, a database sync and a directory
sync for the measured inserts. Each one needs its own publication.
Exclusive WAL with FULL sync avoids a shared-memory file and took one
batch per steady insert. WAL setup and checkpoints can add syncs. Report
the observed batch count separately from object requests.

## Wipe boundary

The drill keeps its expected values and the mock store outside the
writer. It disables VFS I/O before closing SQLite so close cannot
checkpoint or publish a rollback, abandons the remote image and removes
only its marked scratch directory. A fresh writer takes over and runs
SQLite recovery, an integrity check and an exact ordered row comparison.
The last wipe follows the last acknowledgement. This models total loss
of writer state within one process. It leaves process termination and
provider-specific failure behavior for separate experiments.
