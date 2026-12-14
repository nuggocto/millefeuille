# 0009. Persist write epochs and assign owners in the lab

## Ownership

One authority serves a lab. Its caller serializes lease changes and
write admission. Each volume has a last epoch and at most one owner.
Node IDs start at one. Acquisition requires a vacant volume. Takeover
can check the current owner or proceed unconditionally. Both increment
the epoch, including a takeover by the same node. Release checks both
owner and epoch and preserves the counter. Exhaustion stops new grants.

The authority uses its own directory. An exclusive lock on
`authority.lock` stays in place across catalog replacements.
`authority.mf` contains the eight bytes `MILLEAUT`, a 32-bit version
of 1, a 32-bit count, sorted entries and a trailing CRC32C over all
preceding bytes. Each entry holds the 16-byte volume ID, 64-bit last
epoch and 64-bit owner. Zero denotes a vacancy. Integers are little-endian.

Write the complete next catalog to `authority.tmp`, sync and close it,
rename it over `authority.mf` and sync the directory before returning
the lease. Rewriting the whole table costs linear time per change and
keeps recovery simple for a small lab. After a publication I/O error,
verification fails and mutations require recovery. Reopen validates the
catalog before removing an abandoned temporary file and syncing the
directory. A corrupt catalog fails closed. A lost reply requires a fresh
lookup because the new catalog may already be durable.

## Local fence

Manifest format 2 stores a little-endian 64-bit write epoch at offsets
116 through 123. Format 1 implies epoch zero. Reserved bytes through
offset 4091 must be zero in either format. The existing
[four-copy publication rule](0001-commit-evidence.md) applies across
formats. A later generation with a lower epoch is invalid.

Adoption requires a healthy volume and a clean durable frontier. An
equal epoch is a no-op. A higher epoch publishes only a new generation
and epoch, then drops any staged compaction work. This prevents a new
owner from committing buffered writes from its predecessor. Client and
maintenance mutations require the exact persisted epoch once it is
positive. Reads remain available.

The volume checks a number. The authority checks who owns it. A lease
change alone cannot stop a caller holding an old volume handle. The
coordinator must stop old admissions, settle pending writes, verify the
lease and install the fence before enabling a new writer. These are
separate durable operations. After an interruption check both stores
before resuming. This authority assumes a single process with serialized
access and provides no distributed consensus or automatic expiry.

## Comparing copies

The manifest root binds physical locations and the snapshot catalog.
Relocation can change it without changing a single logical byte.
Compare live images or individual snapshots by hashing verified 4 KiB
blocks in ascending block order with BLAKE3. Include zero blocks.
Compare geometry and durable frontiers separately and quiesce live
writes before comparing durable copies.
