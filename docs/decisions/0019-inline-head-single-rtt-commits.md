# 0019. Publish small remote commits in one round trip

Version 2 uploaded a delta and a commit record before replacing `head`.
Even a single block write needed two round trips and left an old commit
record to delete. Version 3 puts the descriptor and small deltas in
`head`. One successful `If-Match` PUT publishes the entire batch.

## Wire format

Each frame starts with four magic bytes and a u16 version of 3. A u32
CRC32C covers all preceding bytes. Integers are little-endian u64 unless
specified otherwise. Readers reject versions 1 and 2 as `Corrupt`.

`MFRH` stores these fields in order.

| Fields | Encoding |
| --- | --- |
| Volume ID, block count, write epoch | Three integers |
| State, owner ID | u8 (0 vacant, 1 occupied), then an integer |
| Commit sequence, last operation ID, commit epoch | Three integers |
| Logical digest | 32-byte [MFRT root](0017-sparse-remote-volume-and-merkle-digest.md) |
| Base | u8 presence flag, then a reference if present |
| Deltas | Count, then ordered entries with inclusive start and end sequences and a u8 tag |

Tag 0 carries a reference. Tag 1 carries a byte length and a complete
`MFRD` frame, including its own CRC. Each reference holds a u16 key
length, key bytes, the full BLAKE3 digest and the object length.
External deltas use `delta-<start>-<end>-<hash>` and sparse bases use
`base-<seq>-<hash>`. The hash in the key is the first 16 digest bytes
in hex. The [delta and base layouts](0015-remote-durable-flush-and-head-protocol.md)
otherwise stay the same. There is no `MFRC` object.

An empty volume has zero commit sequence, operation ID and commit epoch,
with no base or deltas. Opening or taking over increments the write
epoch and preserves the commit epoch. Replay checks that frame epochs
never decrease and that the last frame matches the commit epoch, even
after several owners have opened the volume without writing.

## Publication and recovery

Charge the complete inline frames against `max_inline_head_bytes`
(default 256 KiB). First drop deltas covered by a ready base. If the
next frame fits, append it inline. Otherwise upload it with
`If-None-Match: *` before replacing the head. Set the budget to zero
to store all new deltas externally. Each head update resends the retained
inline bytes, so a larger budget trades upload bandwidth for fewer requests.

The [compaction worker](0018-bounded-lru-cache-and-async-compaction.md)
copies the head and its inline bytes under the mutex. Bases always live
in external objects. After publication, delete only the previous base
and covered external deltas. Close can adopt a ready base at the same
sequence before marking the head vacant.

Cold recovery fetches the head once, claims it with `If-Match`, then
issues one GET per base or external delta. Inline frames need no GETs.
Both forms use the same decoder. Check every operation, contiguous
coverage through the committed sequence and the recovered Merkle root.

On a lost reply or conflict, stop admission and read the head once.
Check ownership and compare the bytes with the exact proposal. A match
confirms publication and supplies the next ETag. A new owner fences the
writer. If the previous sequence and operation ID remain, return
`OutcomeUnknown`. A delayed PUT could still land. Keep its objects and
never retry it with the readback ETag.

## When to compact

Let `N` be `compact_after_deltas` (8 by default). Start the worker at
`N` external deltas or `4N` total deltas, whichever comes first. The
first limit controls cold-start GETs. The second bounds replay work even
when every frame fits inline. An inline frame consumes head space but
adds no GET, so counting it like an external object rebuilt large bases
too often.

At `2N` external or `8N` total deltas, the next flush waits for a base.
A failed rebuild at that point returns an error and leaves writes pending.
Synchronous compaction counts the proposed frame and publishes a base in
the batch that reaches either starting threshold.

The earlier Giga run published 176 bases. Each base rewrote the live
image. Those uploads account for most of the estimated bandwidth cost.
The recorded total also includes head resends and external deltas.
