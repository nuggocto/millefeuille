# 0001. Keep four copies of the committed frontier

## Decision

Use four 4 KiB slots in `manifest.mf`. Each little-endian record names the
volume, generation, durable sequence, checkpoint ID and sequence, first and
last segment IDs, byte end of the last segment, and BLAKE3 root digest.
CRC32C covers the entire slot except the final four checksum bytes.

Initialize all four slots at generation zero, sync the file, then sync its
parent directory. Before publication the caller must sync the referenced
files and any new directory entries. Write slots 0 through 3 in order,
syncing the manifest after each write. Acknowledge only after the fourth
sync. This costs four file syncs per publication and leaves at most one
slot in flight.

With two alternating slots, a torn update and damage to the latest
acknowledged slot can leave the same evidence. Trusting the older slot
would silently lose an acknowledged commit in the second case.

## Recovery

Reject a missing or incorrectly sized manifest. Require at least three
checksum-valid slots. Reject foreign volumes, unsupported formats, conflicting
payloads at one generation, generation gaps, or a decreasing durable sequence.
For two adjacent generations, use the following counts in any slot order.

| Copies of G | Copies of G+1 | Bad CRC | Select |
| --- | --- | --- | --- |
| 4 | 0 | 0 | G |
| 3 | 0 | 1 | G |
| 3 | 1 | 0 | G |
| 2 | 1 | 1 | G |
| 2 | 2 | 0 | G+1 |
| 1 | 2 | 1 | G+1 |
| 1 | 3 | 0 | G+1 |
| 0 | 3 | 1 | G+1 |
| 0 | 4 | 0 | G+1 |

A crash before the reply can leave either generation committed. A caller
that lost the reply cannot infer the outcome. After acknowledgement, one
bad CRC leaves three copies of the acknowledged record. Two or more bad
CRCs return `Corrupt`. This model assumes checksums detect damage. Replacing
multiple slots with intact older records can mimic an interrupted publish.

The volume layer must verify the selected root and extents before repair.
On failure return `Corrupt` without trying an older root. Sync the manifest
first because a process restart can still see cached writes. Repair a bad
slot before replacing any stale copy. Otherwise a tear during repair could
leave two bad slots. Sync each repair and start the next publication only
with four matching copies. A sync failure stops publication with
`RecoveryRequired`.

## Evidence

The simulator recovered a complete generation at all eight publication I/O
boundaries and after the final sync. It passed all 16,384 torn prefixes
and 128 seeded sector-reordering cases. Of the 15 nonempty subsets of slots
damaged after acknowledgement, four recovered and repaired to four matching
copies. The other eleven returned `Corrupt`.

Tests also interrupted repair, failed each publication sync, lost the initial
directory entry, and rejected checksummed conflicts. These tests cover the
manifest. Checkpoint and segment verification depend on the volume layer.
