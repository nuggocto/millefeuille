# 0010. Replicate an ordered prefix and bound resync

## What a successful flush means

The primary numbers writes and discards with its source log sequence.
It commits the source prefix before shipping. This costs a local flush
even for `ship()`, but prevents a source restart from reusing a shipped
sequence for different bytes. The follower has its own log sequence.
Copying four blocks at source sequence 100 can take four local records.

| Mode | Required for flush or FUA | Effective durable sequence |
|---|---|---|
| Local | Source commit | Source durable |
| LocalPlusOne | Source commit and a fresh follower durable ACK for the prefix | Lower of source and follower durable |

A receive ACK means the follower applied the entry in order. A duplicate
returns current progress. A gap reports the next expected sequence and
leaves the image alone. A follower crash drops received progress beyond
its durable marker. A lost reply can hide a successful commit. Retry the
flush to learn progress. Disconnection, failed sync and fencing all
prevent a LocalPlusOne success.

## Follower recovery

`replica.mf` contains the volume ID, epoch, replicated durable sequence
and an incomplete-copy flag. The 48-byte little-endian record has magic
`MFRS`, format 1 and a trailing CRC32C. Sync and close `replica.tmp`,
rename it over the marker, then sync the directory before replying.
Reopen validates the marker, removes staging debris and syncs the
directory. Corrupt records fail closed.

An ordinary flush commits the follower volume first. A crash before
marker publication can leave its log ahead of the marker. Replay the
missing suffix in order. Reapplying whole-block writes and discards
restores the same image. Synchronize before using a recovered copy.

A replacement image requires the opposite first step. Persist an
incomplete marker with sequence zero before touching any block. Reject
normal traffic with a resync gap until every block arrives in order,
including explicit discards for zeroes. Verify the logical BLAKE3 digest,
flush the volume, then publish the complete baseline. After interruption,
start a fresh copy. A partial image has no usable logical digest.

## Bounded repair

The source keeps a volatile retransmit ring. Replay a retained gap in
order. A missing entry, a lost window on restart or an incomplete marker
can require a sealed COW snapshot. Stream its live blocks, wait for the
baseline durable ACK, release the snapshot and replay the retained delta.
User snapshot catalogs stay local. The default window holds 32 entries.
A delta larger than the window or two unsuccessful copy rounds returns
`ResyncBoundExceeded`. Transport failures return immediately.

A resync consumes a snapshot slot. Cancel an abandoned session while
still authorized. A source crash or loss of ownership can leave the
durable snapshot behind. The coordinator must track its ID for cleanup.
Recovery cannot infer which snapshots the user wants to keep.

## Fences and transport

The coordinator serializes lease changes and primary operations. The
primary checks its installed epoch and any attached authority before
admission and around each exchange. Losing the lease or receiving a
stale-epoch rejection permanently fences that primary.

The follower checks the volume ID and persisted epoch on every request.
A higher epoch with pending writes closes admission. Reopen to discard
the uncommitted tail and present the new epoch first. A populated copy
requires a new baseline across an epoch change. Check the local log as
well as the marker because the first volume flush can survive a failed
marker publication. Install the new fence before allowing traffic from
the new owner.

One Unix socket worker owns the follower. Each exchange uses a 16-byte
`MFRP` header with version 1, tag, reserved byte, length and CRC32C over
the header prefix and payload. The payload is at most 4,137 bytes.
The simulator uses the same synchronous request and reply handlers.
