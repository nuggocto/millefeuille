# 0006. Relocate live blocks before reclaiming sealed segments

## Compaction

Select a sealed segment with live entries in the current map. Automatic
selection ranks candidates by file length minus the seal and live write
records. It skips fully live and fully dead segments and breaks ties by
lowest segment ID. GC can reclaim a fully dead segment once its last
reference goes away. A snapshot can delay reclamation after compaction.

Verify the selected segment through its seal and save the live locations
in record order. This costs a full source scan at the start. Each copy
step reads one verified block. The following step compares segment ID,
offset and sequence against the current map before appending anything.
A mismatch drops the staged bytes without consuming a sequence. Otherwise
append a normal write with a fresh sequence and use compare-and-relocate
to update the live COW page. These two actions run in one synchronous step.

Finish with a checkpoint. Recovery needs no compaction journal. A relocation
that reached the durable frontier replays like any other write. Uncommitted
suffixes disappear on open. Aborting drops pending work and keeps records
already appended.

## Collection

Protect the live map, snapshot maps, selected checkpoint map, replay range
through the active segment, staged compaction source and all reader pins.
An unflushed overwrite can remove the last visible reference to a block
that a crash would restore. Reading the selected checkpoint during planning
protects that predecessor until the next checkpoint. It also keeps the
source safe across an aborted compaction.

A reader pin captures the segment IDs in the live and snapshot maps and
the replay interval at acquisition. A later checkpoint or snapshot deletion
cannot shrink that pin. Pins expire on release or close.

Open removes orphan files from interrupted publications. It leaves older
checkpoints for explicit collection. GC recomputes the plan, unlinks only
unprotected segments below the replay range and superseded checkpoints,
then syncs the directory. A crash can leave any subset of these files.
Repeating collection is safe. Full replay reports `HistoryCompacted` when
unprotected history is missing. A missing protected segment is corruption.

## Capacity

The 60-byte version 2 volume marker stores a little-endian byte limit
under its CRC32C. Zero and legacy 52-byte markers mean unbounded capacity.
Account regular file lengths once per directory entry, including pinned
segments, superseded checkpoints and temporary files. This is a lab byte
budget. Filesystem allocation rounding and space used outside the lab can
still cause an I/O failure.

Reserve two maximum segments and two maximum checkpoints. A maximum
checkpoint includes the header, all 16 descriptors, one location per
block and both map and file digests. The minimum budget also fits the
marker, four manifest slots and one write. Cap the 80% warning and 90%
refusal thresholds at capacity minus reserve. On a tight volume these
thresholds can coincide.

Check client growth before accepting a sequence or flushing for snapshot
creation. Include any rotation seal and both new map files where applicable.
Maintenance can use the reserve up to the byte limit. Repeated maintenance
without GC can exhaust it. Collect superseded files before retrying.
A projected refusal leaves the volume healthy. A failed sync requires
recovery.
