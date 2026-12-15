# 0018. Bound resident blocks and build remote bases in the background

The sparse image grew with every live block. Periodically, the caller
that flushed a small SQLite change also had to encode and upload the
whole image. We want to choose how much block data to keep resident
and let new deltas commit while a base upload is in progress.

## Block residency

Leave `cache_bytes` unset to keep all live blocks in memory. Otherwise
reserve one slot per complete 4096 bytes, up to the volume size. Reject
budgets smaller than one block. Each live address maps to a slot or to a
spill location. The slot pool has a free list and a doubly linked list
ordered by last use. Hits, overwrites and fills move a slot to the most
recent end. Eviction reuses the oldest slot without allocating.

Create a private file with exclusive creation and mode 0600 under
`/tmp`, then immediately unlink it. Write each victim at its logical
byte offset before reusing its slot. A failed write leaves the victim
resident. Require a full block and a matching leaf hash on a spill read.
Discard removes membership, so stale spill bytes cannot reappear.
Allocated spill space can persist until the file closes.

The [logical digest](0017-sparse-remote-volume-and-merkle-digest.md)
covers the same live image regardless of residency. Base encoding reads
in address order without changing recency. A wipe drops the file and
all slots. Only the remote head selects recoverable data.

The limit applies separately to the foreground and worker trees. Budget
for both, plus live address maps, hashes, pending writes, downloaded
objects, sorted IDs and the encoded base. A memory-backed `/tmp` also
consumes RAM for spill data.

## Publication

By default, start one worker after publishing a commit with at least
`compact_after_deltas` deltas. Copy the commit references while holding
the volume mutex. The worker fetches and replays that immutable prefix in
a separate tree, checks its logical digest and uploads a sparse base
with `If-None-Match: *`. The worker never writes the head.

Suppose the worker covers deltas through sequence 80 and the writer
publishes through 95 while it runs. The next batch adopts the base at
80, keeps the deltas covering 81 through 95 and appends its own delta.
Version 2 already encodes this sequence. Only a successful
[conditional head update](0015-remote-durable-flush-and-head-protocol.md)
permits deletion of the previous base and covered deltas. An uncertain
publication can still land, so its proposed base must remain available.

At twice the threshold the next flush waits for a base before adding a
delta. A failed rebuild leaves the published prefix intact. At the limit
the caller sees the failure and can retry the pending batch. Set
`async_compaction = false` to encode the visible tree inline at the
threshold and avoid background GETs.

Both shutdown paths stop and join the worker. Close adopts a ready base
with the final batch or publishes a new commit record at the same durable
sequence before releasing ownership. A fenced writer or a canceled
upload can discard a known unused base. Abandon starts no cleanup requests.
A crash or failed cleanup can leave unreachable objects.
