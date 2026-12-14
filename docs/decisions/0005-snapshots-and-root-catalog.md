# 0005. Publish snapshots through the checkpoint catalog

## Decision

Use the existing four-copy manifest to commit the live map and the complete
set of snapshot roots together. A directory listing cannot tell whether a
snapshot file belongs to a completed creation or an interrupted deletion.

A snapshot file such as `snp-0000000000000001.mf` contains a 72-byte
little-endian header, the canonical map and a 32-byte BLAKE3 trailer over
both. The header includes the snapshot magic and version, volume ID,
snapshot ID, creation sequence, block count, segment size limit, map length
and CRC32C. The map points to records in sealed segments.

Checkpoint version 2 extends [the checkpoint layout](0003-checkpoint-recovery.md)
with a catalog between the header and map. The trailer covers all three.
The catalog starts with two little-endian 64-bit integers, the highest
issued ID and the active count. Each of up to 16 entries stores a 64-bit
ID, a 64-bit creation sequence and the 32-byte physical map digest. IDs
increase strictly. Creation sequences may repeat and cannot exceed the
checkpoint sequence.

The manifest root is BLAKE3 over `MILLROOT1`, the live map digest and the
encoded catalog, in that order. Before the first snapshot the live digest
alone is the root. This keeps version 1 checkpoints readable. Deleting the
last snapshot retains the highest issued ID in the catalog and root.

## Publication and recovery

Creation flushes pending writes, seals even a partial segment and rotates
to a synced empty segment. It clones the live map, syncs the snapshot file
and directory, then syncs the new checkpoint and directory before publishing
the manifest. The clone shares pages in memory. Each snapshot still costs
a complete encoded map on disk.

Deletion follows the same checkpoint sequence with the descriptor removed.
Only after publication does the engine release the map, unlink the snapshot
file and sync the directory. A failed cleanup can leave a committed deletion.
Reopen to determine the outcome of an interrupted operation. The initial
flush can commit pending writes even if the catalog stays unchanged.

Open verifies every snapshot map and retained block, replays the live tail
and checks the combined root and live blocks before modifying files.
Matching pages in consecutive roots share memory again. A missing or
damaged committed root fails the open. After verification, recovery removes
unlisted canonical snapshot files and syncs the directory. Older segments
remain available to all retained maps.
