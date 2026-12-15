# 0017. Store nonzero remote blocks and hash pages incrementally

A 64 MiB remote volume used to allocate 64 MiB on open and hash all of
it on every flush. Even a single SQLite insert paid that cost. Remote
format version 2 uses a sparse block map and a two-level BLAKE3 tree.
The [head protocol](0015-remote-durable-flush-and-head-protocol.md)
still publishes one frozen prefix per successful conditional update.

## Visible image

Keep one 4096-byte block per nonzero address. An absent address reads
as zeros. An all-zero write and a discard both remove the map entry.
They still take a sequence number and retain their distinct operations
in a delta. Reserve pending space before changing the map. If allocating
a page fails, undo the new block insertion before returning the error.

Group consecutive blocks into pages of 64. Keep one 32-byte digest and
one dirty bit per page. A page with live blocks also holds 64 leaf hashes
and a live count. Remove that entry when the last live block disappears.
The maps can reuse spare capacity after removals. A nearly full volume
can use more memory than a flat array because of that capacity and the
leaf hashes.

## Logical digest

Use the default 32-byte BLAKE3 output at every step. Concatenation
follows increasing logical addresses.

1. Hash each block's 4096 bytes. Precompute the zero block's hash once.
2. Hash each page's concatenated leaf hashes. The last page includes
   only blocks within the volume. Cache the empty page hashes for the
   full page and the actual final length.
3. Hash the four ASCII bytes `MFRT`, the volume's block count as a
   little-endian u64, and the concatenated page digests.

A nonzero write hashes one block. When a caller requests a digest, hash
up to 2048 bytes of leaves per dirty page and reuse the empty page hash
where possible. Clear the dirty bits and hash the root over the whole
page table plus its 12-byte prefix. The table occupies 8 KiB for 64 MiB
and 128 KiB for 1 GiB. Freezing a batch holds the volume mutex while
computing the digest and encoding the bytes it covers.

## Compaction and recovery

Sort the live block IDs and encode only those blocks into a base.
Compaction needs temporary space for the sorted IDs and the encoded
base. Opening a volume starts with the empty tree, applies the verified
base and ordered deltas, and checks the resulting root against the head.
A missing referenced object, a malformed frame or a mismatch returns
`Corrupt`. An empty slot in the block map cannot excuse a missing object.

Version 1 used a flat digest over all logical bytes. Version 2 readers
reject version 1 frames. Use a fresh prefix for a new volume. The local
engine and its snapshots keep their existing digest format.
