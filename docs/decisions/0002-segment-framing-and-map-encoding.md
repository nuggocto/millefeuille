# 0002. Reserve space for a segment seal and encode mapped blocks in order

## Segment boundaries

Use little-endian records with a 36-byte header. The header includes its
own CRC32C and a separate payload CRC32C. A write carries 4,096 bytes and a
discard carries none. Reserve 108 bytes for a seal before every append. When
a record would use that space, seal the file and rotate to the next ID.
This leaves room to close a segment even when it fills exactly.

The seal repeats the last data sequence and uses block ID zero. Its payload
identifies the segment, record count, first and last sequences, data end
offset and BLAKE3 digest of all preceding bytes. An empty segment has zero
sequences. The writer hashes each frame as it appends it. A scanner recomputes
the digest and checks the footer against the records it saw. Replacing a
record with another valid frame can pass both CRCs and still fail this check.

Recovery can scan through an exclusive byte limit supplied by the manifest.
A limit inside a frame gives `Truncated`. A seal must end at the limit.
The volume layer must require seals where expected, reject incomplete
committed extents, and verify the whole scan before exposing replayed data.

## Physical map

Keep a flat array in memory for direct block lookup. Encode the block count
and only the live entries, sorted by block ID. Each entry takes 32 bytes for
the block ID, segment ID, byte offset and sequence. A BLAKE3 trailer covers
the header and entries. The encoding takes 48 bytes for an empty map and
adds eight bytes per live entry compared with storing locations alone.

A decoder checks the expected volume geometry, digest, strict ordering and
location bounds. The volume layer still has to verify the referenced records
against committed extents. Moving a block changes the physical map digest
even when the logical block contents stay the same.
