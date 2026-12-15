# 0011. Verify the live image and fence the source before promotion

## Copy while the source owns the lease

The coordinator borrows a primary, a follower and the lab authority.
Both volumes must have the same ID and block count. The destination
needs a different, nonzero node ID. Serialize primary operations and
lease changes. The authority remains attached to the source during
and after migration.

Use the [bounded replication protocol](0010-replication-and-resync.md)
to seal a snapshot and stream its blocks. Writes between `begin` and
`finishBaseline` accumulate in the source window. Finish verifies
the sealed image, releases the snapshot and replays the delta. Further
`catchUp` calls reduce the work left at cutover. These calls run
synchronously. The caller schedules writes between them.

## Stop writes and compare

`prepareCutover` syncs the last delta and pauses source admissions.
Keep the transport running for that final ACK. Then stop and join the
socket worker. Only the coordinator may now access the follower.
`commitCutover` returns `TargetBusy` while the worker owns it.

Recheck the source lease, including its epoch. Require the accepted and
durable source sequences and both replicated target sequences to equal
the prepared sequence. The target's own log must have no pending writes.
Its record numbers can differ from the source's after compaction or
resync. The new primary continues its own local sequence.

Hash verified blocks in order on both sides. A difference or unreadable
target record stops the transfer before ownership changes. The physical
manifest roots bind segment locations and local snapshots, so comparing
those roots would reject valid copies. The pause includes two full
logical reads. Only the live image moves.

## Transfer ownership once

Persist the authority takeover first. Fence the old primary immediately,
then publish the new epoch on the target. Remove `replica.mf` and sync
the directory before returning the new primary. Retire the follower
handle. A failed cleanup sync requires reopening the target.

| Interruption | Recovery |
|---|---|
| Before takeover | The source retains its lease. Abort or repeat the copy. |
| Authority publication failed | Stop admissions and reopen the authority to learn which lease survived. |
| New lease, old target epoch | Require a complete marker for the preceding epoch and install the new epoch. |
| New lease and target epoch, cleanup interrupted | Remove the old marker if present and sync the directory again. |

Use `completePromotion` on the verified target with its persisted lease.
It never requests another epoch. Keep the follower offline throughout
recovery. Reopening the old source as a writer requires checking its
lease against the authority. Its local manifest alone cannot tell it
that another node took ownership.
