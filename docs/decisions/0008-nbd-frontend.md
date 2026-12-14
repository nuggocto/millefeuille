# 0008. Serve NBD through the local node

## Decision

Expose one live volume on a Unix socket using the
[fixed-newstyle NBD protocol](https://github.com/NetworkBlockDevice/nbd/blob/master/doc/proto.md)
with simple replies. Get the export size through node status. Submit
every block through the same bounded queue as the binary protocol.
The executor retains exclusive access to the volume and COW maps.

Use big-endian fields. Support LIST, INFO, GO, EXPORT_NAME and ABORT.
Reject unknown options with the unsupported reply so clients can
continue negotiation. Cap option payloads at 4,096 bytes. Advertise
flush, FUA and trim with 4 KiB alignment and a 256 KiB transfer limit.

## Requests and durability

Each worker accepts one stream at a time and owns a 256 KiB buffer.
Read an entire write payload before submitting its first block. This
also consumes invalid writes within the limit so the next header stays
aligned. Close the stream on a larger write. Gather every read block
before sending success because a simple reply cannot report a later
checksum failure once the data starts.

Submit blocks in order. A write with FUA uses FUA on the last block,
which commits the preceding writes with one publication. A trim with
FUA flushes after its last discard. Clients can interleave between
blocks. An error can leave a partial update. The caller must check
state before retrying. Queue saturation and storage faults return
EIO, capacity refusal returns ENOSPC, invalid requests return EINVAL
and closed node admission returns ESHUTDOWN.

## Shutdown

The worker count bounds active sessions. Further clients wait in the
kernel listen backlog. Shutdown stops acceptance and wakes idle reads.
An eventfd wakes workers waiting for space to send a reply. This lets
a slow reader lose its reply without holding up shutdown. Workers
wait for admitted storage calls to finish before they exit.

The CLI blocks SIGINT and SIGTERM before spawning workers. It polls
a signalfd and a pipe whose writer closes when the node starts shutdown.
On a signal it drains the NBD workers before stopping the executor.
A binary shutdown closes node admission immediately. In either case
the CLI joins the workers, removes both socket paths and closes the
volume. Neither disconnect nor shutdown adds a flush.
