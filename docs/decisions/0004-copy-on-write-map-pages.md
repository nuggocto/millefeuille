# 0004. Share map pages across clones

## Decision

Give each map its own table of pointers. Each pointer covers 1,024 block
IDs. An empty range needs only a null pointer. A clone copies the table
and takes a reference to each populated page. The first write to a shared
page allocates a private copy before releasing the old reference. A failed
allocation leaves both maps intact.

Discarding a page's last entry drops the reference directly. Each page
stores its allocating allocator so any clone can release the last reference.
The caller must keep that allocator alive. Operations on related maps run
serially because the reference counts are ordinary integers.

Relocation checks the segment ID, offset and sequence before splitting a
page. A stale copy cannot overwrite a newer write or undo a discard.

## Cost and compatibility

Cloning a flat 1 GiB volume map copies 8 MiB. Sharing pages reduces that
copy to a 2 KiB pointer table plus 256 reference increments for a full map.
The first write to each shared page costs a 32,800-byte allocation on
Linux x86_64. Roots that change every page lose the memory savings.

Both maps stream live entries in block order through the same encoder.
Sharing and page boundaries stay in memory. Checkpoint bytes and physical
digests follow [the existing format](0002-segment-framing-and-map-encoding.md).
