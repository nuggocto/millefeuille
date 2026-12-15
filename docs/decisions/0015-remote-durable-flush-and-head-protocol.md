# 0015. Publish remote flushes through one conditional head

A container can lose its entire local disk. A successful flush must leave
enough evidence in the object store to recover the acknowledged prefix.
Keep one mutable object named `head` in a dedicated prefix per volume.
Only this object selects a commit. Listing objects or guessing the highest
sequence could expose a batch whose writer lost ownership.

## Ownership

Create an occupied head at epoch 1 with `If-None-Match: *`. A normal open
requires a vacant head. A supervisor can take over an occupied head after
confirming the old container stopped. Both operations increment the epoch
and replace the head with `If-Match` on the observed ETag. Keep the quotes
and treat the ETag as opaque.

Acquire ownership before loading the referenced objects. This prevents a
writer from publishing a compaction and deleting the objects a normal
opener is about to read. A failed recovery leaves the head occupied.
A clean close flushes pending changes, then conditionally marks the head
vacant. A fenced or uncertain handle can only release local resources.

## Group commit

A write or discard takes the next sequence under a mutex and updates the
visible block image. The first caller that needs a flush freezes a batch
through the current accepted sequence. It computes the logical digest and
encodes the payload under the mutex, then releases the mutex for network
I/O. Later writes accumulate in the next batch. Each waiting caller checks
its target against the durable sequence when the publisher wakes it.

The publisher creates a delta and its commit record with
`If-None-Match: *`. Their names and hashes are known before either upload
begins. The two PUTs can overlap. Both must succeed before the publisher
can replace the occupied head with `If-Match`. This last PUT publishes
the batch. A failed immutable upload leaves the previous head intact.

When another delta would reach the compaction threshold, encode the
frozen image as a sparse base and publish a commit with no deltas in the
same head update. This avoids uploading a delta that the new base already
covers. After a successful publication, attempt to delete the previous
commit and any base and deltas the new commit replaced. Interrupted
uploads and failed deletes can leave unreachable objects. Recovery never
depends on collecting them.

## Lost replies and conflicts

For a timeout, lost response, HTTP 409 or HTTP 412 on publication, close
write admission and fetch the authoritative head. A different epoch or
owner permanently fences the handle. Otherwise compare the entire
proposed head, including the operation ID, commit digest and sequence,
and verify the referenced commit. An exact match proves the batch landed
and supplies the new ETag. If the previous head still holds, report
`OutcomeUnknown` and require recovery. A delayed request could still
arrive. Never retry by substituting the ETag from the readback.

A new owner claims the head with its own conditional update. If the
delayed request lands first, the claim fails and the supervisor must
read the newer state. If the claim wins, the delayed request cannot
overwrite the new epoch.

## Evidence and recovery

All four formats start with four magic bytes and a little-endian u16
version of 1. A little-endian CRC32C covers every preceding byte. Keys
have a u16 byte length. Counts, IDs, sequences and byte lengths use u64.
State, base presence and operation tags use one byte. Immutable names
include the first 16 bytes of their BLAKE3 hash in hex. Each reference
carries the full 32-byte digest.

| Magic | Object | Contents |
| --- | --- | --- |
| MFRH | `head` | Geometry, epoch, occupancy, owner, frontier, last operation, logical digest and commit reference |
| MFRC | `commit-<seq>-<hash>` | Identity, epoch, frontier, operation, geometry, logical digest, optional base and ordered delta references |
| MFRD | `delta-<start>-<end>-<hash>` | Volume, epoch, inclusive sequence range and ordered operations. Only writes carry 4096 bytes |
| MFRB | `base-<seq>-<hash>` | Volume, epoch, frontier, block count and nonzero blocks in ascending address order |

Start with zero blocks. Check the commit against the head, apply the
optional base, then replay contiguous deltas through the exact frontier.
Reject malformed frames, missing references, invalid addresses, backwards
epochs or a digest mismatch as `Corrupt`. Hash every logical block in
address order, including zeros, to match the reference engine.

The full image occupies 4096 bytes per block in memory. Each batch hashes
the entire image, and a dense compaction needs another image-sized upload
buffer. The unacknowledged write budget bounds pending work separately.
