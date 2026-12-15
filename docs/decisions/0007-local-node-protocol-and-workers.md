# 0007. Serialize volume requests on one bounded executor

## Ownership and admission

The node borrows an open volume. Its executor thread makes every volume
call, including reads and status queries. This preserves the single-writer
contract and the [ordinary page reference counts](0004-copy-on-write-map-pages.md).
A blocked file sync delays later requests, but does not hold the queue
mutex.

Allocate a fixed pool of request slots and a FIFO ring of slot pointers.
An admitted request owns its input bytes. A pending slot belongs to the
submitter and executor. If the submitter times out, the executor keeps
the slot until completion. If the executor finishes first, the submitter
keeps the slot until it takes the result. A full pool returns `QueueFull`
before admission. The bound includes executing and timed-out work.

One accept thread assigns sockets to a fixed set of connection workers.
Each handles one request at a time. Excess connections close immediately.
A malformed frame closes only that connection. Replies use nonblocking
sends so a peer that stops reading cannot prevent a join. An incomplete
send closes the stream. Losing a reply gives no evidence that a mutation
failed. Request IDs correlate replies and provide no deduplication.

## Wire format

Use little-endian fields and a 28-byte header. CRC32C covers the payload
and, separately, the first 24 header bytes. Reject unknown tags, nonzero
flags and invalid lengths before reading a payload. The maximum is 4,104
bytes. Decode success replies against the original operation.

| Offset | Bytes | Field |
|---:|---:|---|
| 0 | 4 | ASCII `MFND` |
| 4 | 2 | Version 1 |
| 6 | 1 | Operation or result code |
| 7 | 1 | Flags, zero |
| 8 | 8 | Request ID, echoed in reply |
| 16 | 4 | Payload length |
| 20 | 4 | Payload CRC32C |
| 24 | 4 | Header CRC32C |

IDs and sequences are unsigned 64-bit values. Snapshot ID zero selects
the live view on reads.

| Tag | Operation | Request payload | Success payload |
|---:|---|---|---|
| 1 | Read | Block ID, snapshot ID | 4,096 bytes |
| 2 | Write | Block ID, 4,096 bytes | Sequence |
| 3 | FUA write | Block ID, 4,096 bytes | Durable sequence |
| 4 | Flush | Empty | Durable sequence |
| 5 | Discard | Block ID | Sequence |
| 6 | Create snapshot | Empty | Snapshot ID |
| 7 | Delete snapshot | Snapshot ID | Empty |
| 8 | List snapshots | Empty | 32-bit count, ascending IDs |
| 9 | Status | Empty | [128 bytes](0014-readonly-tui.md) |
| 10 | Shutdown | Empty | Empty |

The first 67 bytes of status carry four 64-bit values (block count and accepted, OS-written
and durable sequences), a 32-bit snapshot count and three 64-bit byte
counts (used, capacity, reserve). This prefix ends with pressure
(0 normal, 1 low, 2 hard refusal), healthy, 32-bit in-flight count and
shutting down. Pressure and booleans occupy one byte each. In-flight
counts other occupied slots.

Code zero means success. Codes 1 through 10 denote out of bounds, no
space, corruption, recovery required, snapshot missing, snapshot limit,
invalid request, shutting down, queue full and I/O error, respectively.
Error replies have empty payloads.

## Shutdown

Shutdown closes admission under the queue mutex, wakes the listener and
idle readers, then lets the executor drain the FIFO. The wire operation
bypasses the queue so it can acknowledge initiation even at saturation.
The owner joins the accept thread, connection workers and executor, waits
for direct submitters to release completed slots, closes the listener and
unlinks its path. Shutdown adds no flush. Only successful flush and FUA
operations, or other operations that publish the durable prefix, guarantee
persistence.
