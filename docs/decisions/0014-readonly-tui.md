# 0014. Observe the node from a separate terminal client

Only `millefeuille-tui` and its tests import libvaxis. Pin its MIT-licensed
source by commit and package hash. The node owns the volume and continues
serving clients if the terminal stalls or exits.

Each poll opens a nonblocking Unix socket and requests `status`, then
`list_snapshots`. The two replies share a 500 ms budget. Close the socket
after each poll so an idle display holds no connection worker. A failed
poll replaces the display with the error. The next poll starts fresh.

Both calls use the bounded executor. A busy node can delay or refuse
them. The status extension reads in-memory fields and adds no scan to
the existing capacity check. The two calls can straddle a snapshot
change, so display the count and IDs from the same list reply.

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
