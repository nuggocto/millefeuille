# 0014. Observe the node from a separate terminal client

Only `millefeuille-tui` and its tests import libvaxis. Pin its MIT-licensed
source by commit and package hash. The node owns the volume and continues
serving clients if the terminal stalls or exits.

The polling worker waits 100 ms between polls by default (minimum 25 ms).
Each poll opens a nonblocking Unix socket and requests `status`. If
`snapshot_count` is zero, the snapshot list is empty. Otherwise the worker
requests `list_snapshots` with the time left in the 500 ms poll budget.
Close the socket before posting the result so an idle or stalled display
holds no connection worker. A failed poll replaces the display with the
error. The next poll starts fresh.

The terminal blocks on the Vaxis queue, drains pending events and draws
at most once per batch. A separate task posts a tick every 100 ms while
motion is enabled. With `--no-motion` or after `m` turns motion off, the
task waits without a timer until `m` turns it back on. Redrawing never
requests data. A task reads `SIGINT` and `SIGTERM` through Linux
`signalfd` and posts a quit event so an idle terminal wakes on shutdown.

The `t` key and `--theme` select between Kanagawa Dragon (dark) and
Rosé Pine Dawn (light), with `--theme auto` following terminal dark/light
detection. The sparklines retain 64 polls of accepted and durable sequence
changes. A lost connection or a sequence regression clears that history.

The display only observes the node. In `mise run demo:live` a separate
client generates writes, flushes and snapshots on a disposable volume.
The launcher joins that client before stopping the node.

Both calls use the bounded executor. A busy node can delay or refuse
them. The status extension reads in-memory fields and adds no scan to
the existing capacity check. When a poll needs both calls, a snapshot can
change between them. Use the list reply for both the count and the IDs.

## Status payload

The [node header and tags](0007-local-node-protocol-and-workers.md)
stay unchanged. Status grows from 67 to 128 bytes. Both peers validate
the exact payload length, so upgrade clients that read status together
with the node. The original 67 bytes retain their offsets.

| Offset | Bytes | Little-endian field |
|---:|---:|---|
| 67 | 8 | Write epoch |
| 75 | 8 | Checkpoint ID |
| 83 | 8 | Checkpoint sequence |
| 91 | 8 | First replay segment |
| 99 | 8 | Active segment |
| 107 | 1 | Compaction active |
| 108 | 8 | Source segment |
| 116 | 4 | Completed candidates |
| 120 | 4 | Total candidates |
| 124 | 4 | Read pins |

An idle job has zero source, cursor and candidates. An active job reads
a sealed segment and advances its cursor after relocating or skipping
each candidate. The cursor may reach the total before the job publishes
its checkpoint.
