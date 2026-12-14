# 0003. Start checkpoint replay at a fresh segment

## Decision

A checkpoint flushes pending writes, seals the active segment and rotates to
a new one. Sync the empty segment and its directory entry. Write and sync the
checkpoint, sync its directory entry, then publish the new manifest. The
manifest names the new segment as both ends of the replay range, initially
with a committed length of zero.

A checkpoint file has a 72-byte little-endian header, the canonical block
map and a 32-byte BLAKE3 digest of the header and map. The header includes
a CRC32C. The reader derives the map length from the file size and checks
it against the volume geometry before allocation. It reconstructs the
expected header from the marker, manifest and length and compares every byte.

Rotation costs a seal, a file creation and extra syncs. In return, replay
always begins at byte zero. No checkpoint has to serialize an in-progress
segment hash.

## Recovery order

1. Select the manifest and verify the checkpoint it names. Checkpoint entries
   must precede the replay range and stay within the checkpoint sequence.
2. Scan each segment in the range. Require complete seals before the final
   segment, stop at the committed byte end in the final segment and require
   consecutive data sequences through the durable frontier.
3. Check the physical map digest and every live location. The scanner already
   verified records in the replay range. Read older live records individually
   and check their framing, payload, block ID and sequence. A bad reference
   fails the open with `Corrupt`.
4. Repair the manifest, truncate and sync any uncommitted suffix, then remove
   canonical segment and checkpoint files above the selected IDs and sync the
   directory. Keep older files. The checkpoint may still point into them.

The final scanner transfers its file and incremental BLAKE3 state to the
writer. If the committed extent ends in a seal, the next append rotates.

The checkpoint limits sequential replay. Opening still costs one positional
read per live block retained from before the checkpoint. Full replay starts
at segment one and verifies all committed history, including overwritten
records in earlier segments.

## Interrupted publication

If rotation reaches disk before publication, the old manifest excludes the
new seal and segment. Recovery removes both after it verifies the old root.
Once the new manifest wins the quorum, its files must verify. Recovery never
tries an older checkpoint on failure.

A failed sync stops admission. A later manifest sync can fail after enough
copies reached disk to commit a generation. Reopening can therefore reveal
a write for which the caller never received success.
