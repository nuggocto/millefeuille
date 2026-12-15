# Millefeuille Book

Operational and architectural reference for the Millefeuille storage engine.
Updated whenever behavior, layout, setup, or operation changes.

## Status

Millefeuille supports replication, online migration and verified backups.
The separate `Remote` block API can recover a flushed volume from object
storage after losing all local state. The SQLite VFS stores the database
and its journal or WAL on that volume.
The synchronous Zig API supports writes, discards, durable flush, FUA,
checkpoints, COW snapshots, incremental compaction, reader pins, GC and
capacity limits. The same engine runs on Linux files and the seeded
simulator. Use a marked lab directory and synthetic data.

The specification lives in `PROJECT.md` and repository rules live in
`AGENTS.md`.

## Toolchain and checks

- **Compiler:** Zig `0.17.1` on Linux `x86_64`
- Install the SQLite headers and library for the full build and tests
  with `sudo apt-get install libsqlite3-dev` on Debian or Ubuntu.
- **Format check:** `zig fmt --check .` (or `mise run fmt:check`)
- **Type check:** `zig build check` (or `mise run check`)
- **Tests:** `zig build test` and `zig build test -Doptimize=safe` (or `mise run test`, `mise run test:safe`)
- **Build:** `zig build` and `zig build -Doptimize=safe` (or `mise run build`, `mise run build:safe`)
- **Task runner (`mise.toml`):** run `mise tasks` to list shortcuts (`mise run ci`, `mise run demo`, `mise run node`, `mise run tui`, `mise run tui:once`, `mise run node:reset`, `mise run nbd:interop`, `mise run r2:drill -- ...`). Set `MILLEFEUILLE_LAB` to override the default `/tmp/millefeuille-lab` directory.

## Using the package

Use `Volume.init(allocator, storage, geometry)` once in an empty lab
directory. It locks and marks the directory, syncs the first empty segment
and publishes generation zero. Use `Volume.open(allocator, storage)` on
restart. Both return an owned `*Volume` so the lab stays at a stable address.
Keep the allocator and storage backend alive until `close()` returns.
Closing releases the lock, handles and memory without flushing pending writes.

`write` and `discard` return their sequence after append. Reads see the
change immediately. `flush` returns the durable sequence after publication.
`fuaWrite` writes and flushes the entire prefix. Check `frontiers()` for
accepted, OS-written and durable sequences. After a sync failure, the
volume rejects further mutations with `RecoveryRequired`. A failed reply
does not establish which generation committed.

`checkpoint()` flushes, rotates to a new synced segment, writes a
checksummed map file such as `chk-0000000000000001.mf` and publishes it.
Opening verifies the checkpoint and its snapshots, replays the committed
tail, checks the combined root and reads every retained block. Only then
can recovery repair manifest copies, truncate uncommitted bytes and
remove orphan files. A corrupt committed root or block makes `open`
return `Corrupt`.

`replayFullLog(allocator)` rebuilds a caller-owned flat map from committed
records starting at segment one. It combines that map's digest with the
verified snapshot catalog and checks the manifest root. Compare the flat
map with the live `CowMap` immediately after opening, then call `deinit`
on the flat map. After GC reclaims history, full replay can return
`HistoryCompacted`. Checkpoint recovery still verifies all retained blocks.
`logicalDigest()` hashes visible bytes, including pending writes.

## Write epochs and the lab authority

Use a separate empty directory for `Authority.init(allocator, storage)`.
On restart use `Authority.open(allocator, storage)`. Call `close()` to
release the lock. Closing preserves ownership. Serialize all access to
the authority and coordinate it with write admission.

1. Call `acquire(volume_id, owner)` with a nonzero `NodeId` to claim a
   vacant volume. The first grant has epoch one. Check the returned
   lease with `verify(volume_id, owner, epoch)` before admitting work.
2. Call `volume.adoptEpoch(lease.epoch)` before using the grant. For a
   higher epoch, pending writes cause `UnflushedWrites`. Resolve them
   under the previous owner first. Repeating the current epoch does
   no I/O. Use `writeEpoch()` to inspect the local fence after restart.
3. Pass the epoch first to `writeWithEpoch`, `fuaWriteWithEpoch`,
   `discardWithEpoch`, `flushWithEpoch`, `createSnapshotWithEpoch` and
   `deleteSnapshotWithEpoch`. Checkpoints, compaction and garbage
   collection also have epoch-checked variants. An older epoch returns
   `StaleEpoch`, a newer one returns `EpochNotAdopted` and omitting a
   positive epoch returns `EpochRequired`. The local node and NBD protocols
   carry no epoch and cannot mutate a fenced volume.
4. Stop admissions and drain the old writer before changing ownership.
   `release(volume_id, owner, epoch)` leaves the volume vacant.
   `takeover(volume_id, expected_old_owner, new_owner)` increments the
   epoch. Passing `null` skips the owner check. Verify the grant and
   adopt it on the affected volumes before resuming writes.

After a failed publication, reopen the authority and compare `current`
and `lastEpoch` with the local fence. A lease change and local adoption
commit independently. See [the ownership and recovery rules](decisions/0009-write-epochs-and-authority.md).

For replica comparisons, `logicalDigest()` and `snapshotLogicalDigest(id)`
hash block contents in order, including zeroes. The manifest root
includes physical locations, so it can differ between identical images.
Flush and pause writes before comparing live durable copies.

## Ordered replication

Use two separate lab directories with the same volume ID and block
count. The library replicates the live image. The local node CLI does
not start replication.

1. Open the target volume with `Replication.Follower.open(volume)`.
   Call `ReplTransport.Server.start` on a stable server instance with
   the I/O context, follower pointer and Unix socket path. Give the
   worker exclusive access to that follower and volume.
2. Connect with `ReplTransport.Client.connect(path)`. Initialize
   `Replication.Primary` with the source volume, owner, lease epoch,
   authority pointer, durability mode and `client.link()`. Keep the
   client at a stable address. Serialize primary calls and lease changes.
3. Use `write`, `discard`, `flush` and `fuaWrite`. In `.local`, flush
   waits only for the source. Call `ship()` to commit locally and send
   retained entries, or `syncReplica()` to repair gaps and wait for
   follower durability. In `.local_plus_one`, flush and FUA always
   require both copies. Check `frontiers()` for local progress, follower
   receipt, follower durability and effective durability.
4. On `ReplicaUnavailable`, reconnect and retry synchronization. A
   failed call can have committed locally. On `RecoveryRequired`, stop
   the affected writer and reopen its volume before retrying. Present
   the current lease first. Replace a fenced primary with an authorized
   one. An incomplete follower requires a fresh baseline.
5. Finish or cancel manual resyncs, deinitialize the primary, close the
   client and call `server.shutdown()` before closing either volume.

The retransmit window and resync attempts are bounded. See
[replication and resync](decisions/0010-replication-and-resync.md)
for recovery, snapshot cleanup and epoch changes.

## Online migration

Start with the ordered replication setup above. Choose a different
nonzero node ID for the target. Serialize calls to the primary and
authority. The coordinator moves the live image. Existing user snapshots
stay on their original volume.

1. Call `Migration.begin(&source, &target, &authority, target_owner)`.
   Continue source writes between calls. `finishBaseline()` streams the
   sealed image and applies the accumulated delta. Call `catchUp()` as
   needed while more writes arrive.
2. Call `prepareCutover()` with the link connected. It drains the final
   writes and pauses admission. Close the client and call
   `server.shutdown()` to join the follower worker.
3. Call `commitCutover(allocator, mode, link)` to check the frontiers
   and logical digests, transfer the lease and promote the target. For
   a directly owned follower, `cutover(allocator, mode, link)` combines
   preparation and commit. The mode and link configure the new primary.
4. Use the returned `primary` and retire both old handles. Call
   `deinit()` on each primary when done. The result's `cutover_seq`
   belongs to the old source. The promoted primary uses its own log.
   To reverse replication, reopen the former source as a follower and
   sync it from the new primary under the new lease.

Before takeover, `abort()` releases the temporary snapshot or resumes
paused admissions. A digest mismatch leaves ownership unchanged. If
takeover may have started, reopen the authority and check the owner
before serving writes. If the destination owns the lease, reopen the
target volume with the follower server stopped and call
`Migration.completePromotion(allocator, volume, &authority, target_owner, mode, link)`.
See [cutover recovery](decisions/0011-online-migration.md).

## Online backup and restore

Initialize a separate empty object directory with
`LocalObjectStore.init(allocator, storage)`. On subsequent runs use
`LocalObjectStore.open(storage)`. Keep the instance at a stable address
and call `close()` when done. Its `store()` method returns the same
`ObjectStore` interface used by backup and restore. The caller owns
buffers returned by `get`. Keys are flat names. Put refuses overwrites
and deleting a missing key succeeds.

1. Choose a fresh positive `Backup.BackupId`. Call
   `Backup.begin(allocator, volume, local.store(), id, epoch)` with
   the current write epoch, or `null` for an unfenced volume. Reserve
   one free snapshot slot. Record `job.baseline` for cleanup if the
   process exits during upload.
2. Call `job.step()` until it returns `.committed`, or use `job.run()`.
   Between steps, the source can accept writes, discard blocks, change
   snapshots, compact and collect garbage. The backup retains exactly
   the live image and user snapshots from the start. GC can reclaim
   their old segments once the job releases its read pin.
3. Call `job.abort()` on cancellation or error before closing the
   source or changing epochs. It is safe after completion. A failed
   publication can leave reusable objects. After a lost reply check
   `Backup.readManifest(allocator, store, id)`. A source crash or
   cleanup error can leave the temporary snapshot for the owner to
   delete after recovery.
4. Call `Backup.restore(allocator, fresh_storage, store, id)` in a
   fresh empty lab directory. Close the returned volume normally.
   Restore verifies every image and preserves geometry, volume ID,
   epoch, snapshot IDs and the highest user snapshot ID, including
   deleted IDs. The new log has independent sequence numbers.

Missing objects return `BackupIncomplete`. Damaged data returns
`CorruptBackup`. A failed restore can leave staged files in the
destination. Use a new empty directory for a retry. The ordinary volume
manifest only appears after verification. See the
[format and publication rules](decisions/0012-online-backup-and-restore.md).

## R2 object stores

Pass either adapter's `store()` to `Backup.begin`, `Backup.readManifest`
or `Backup.restore`. Keep the adapter and its configuration strings alive
until the job finishes. Use a relative prefix such as `lab/backups`.
The adapters insert a single slash before each flat key.

- Initialize `R2.S3Store` with `allocator`, `io`, an HTTPS endpoint
  without a bucket or path, `bucket`, `prefix`, `access_key_id` and
  `secret_access_key`. Optional fields include `session_token`, `region`
  (default `auto`) and `timeout_ms`. An immutable PUT uses a conditional
  request. Call `deinit()` when done.
- Initialize `CfR2Store` with `allocator`, `io`, `bucket`, `prefix` and
  a writable `scratch_dir`. The default `cf_bin` is `cf`. Configure
  CLI authentication and account selection first. The CLI checks a
  listing before uploading, so use one writer per prefix.

For conditional updates use `s3.getWithEtag(allocator, key)` and pass
the returned ETag unchanged to
`s3.putConditional(key, bytes, .{ .if_match = object.etag })`.
Other conditions are `.if_absent` and `.any`. Call
`object.deinit(allocator)` and free the returned PUT ETag with the
store allocator. See [R2 storage decisions](decisions/0013-r2-object-store.md).

With `timeout_ms` set, the native adapter runs the HTTP exchange through
`std.Io.concurrent`. At the deadline it cancels and joins the request
before releasing its buffers. A timed-out PUT returns `OutcomeUnknown`.
GET, HEAD and DELETE return `RequestTimeout`. HTTP 409 and 412 remain
conditional failures. Without a deadline, the adapter waits for the
exchange to finish.

### Opt-in R2 drill

Build with `zig build`. Use an existing test bucket with read, write
and delete access. The CLI adapter also needs listing access. Choose
one command. Both write synthetic data and delete the run's objects.

```sh
./zig-out/bin/millefeuille-r2-drill --cf-bucket "$R2_BUCKET" --prefix lab/drills
```

Pass `--cf-bin PATH` to select another executable. For native S3, supply
`R2_ACCESS_KEY_ID` and `R2_SECRET_ACCESS_KEY` through the environment.
Set `R2_SESSION_TOKEN` and `R2_REGION` when needed.

```sh
./zig-out/bin/millefeuille-r2-drill \
  --s3-endpoint "https://$R2_ACCOUNT_ID.r2.cloudflarestorage.com" \
  --bucket "$R2_BUCKET" --prefix lab/drills
```

The drill prints its random subprefix before uploading. It backs up
eight blocks at epoch 3, changes the live source during upload and checks
the restored image and snapshots 1 and 3 after reopen. It rejects a
partial backup and a corrupt manifest. A successful run uploads and
deletes seven objects. If interrupted, inspect the printed subprefix
for leftovers.

The counters cover PUT, GET, HEAD and DELETE attempts. CLI list calls
count as HEADs. Byte counts cover object payloads, excluding headers,
error bodies and listings. Native uploads count sent bytes even on
a failed condition. CLI uploads count successful puts. `zig build test`
uses loopback HTTP and a mock CLI that requires Python 3. It needs no
cloud credentials and never launches the live drill.

## Remote durable flush

Give each volume its own S3 prefix. Reserve it for the volume's `head`,
commits, bases and deltas. Use a thread-safe allocator and keep the S3
client alive until all volume operations finish. For in-memory tests,
use `MockRemoteStore.init(allocator, io)` and pass `mock.store()` in
place of `s3.remoteStore()`. Call `mock.deinit()` after the volume closes.

```zig
const config = millefeuille.Remote.Config{
    .volume_id = 1,
    .owner_id = 42,
    .block_count = 16 * 1024,
};
const store = s3.remoteStore();
const volume = try millefeuille.Remote.create(allocator, store, config);
{
    errdefer volume.abandon();
    const block: millefeuille.Remote.Block = @splat(7);
    _ = try volume.write(0, &block);
    _ = try volume.flush();
}
try volume.close();
```

Use `Remote.open(allocator, store, config)` for a clean restart. It
requires the same volume ID and block count. An occupied head returns
`HeadOccupied`. After confirming the previous writer has stopped, a
supervisor can call `Remote.takeover(allocator, store, config)`. Both
paths acquire a new epoch and verify all committed data before returning.
A missing or corrupt committed object returns `Corrupt`. A failure after
acquisition can leave the head occupied.

`read(id, &block)` sees pending writes immediately. A discard reads back
as zero. Writes and discards return their accepted sequence. A successful
`flush()` returns a durable sequence covering all operations accepted
before that call. Concurrent callers share uploads. The default 16 MiB
`max_unacked_bytes` charges 4096 bytes per operation, including discards
and work already in flight. On `UnackedLimitExceeded`, flush before
submitting more changes.

The default `max_in_flight_uploads` of 2 lets the foreground payload
and commit upload together. Use 1 to serialize those two PUTs.
By default, a separate worker starts after `compact_after_deltas`
published deltas (8). It replays the committed objects, checks the
digest and uploads a base. The next flush adopts the base and keeps
any newer deltas. Use a thread-safe allocator and store with this mode.

At twice the threshold, the next flush waits for compaction. With the
defaults, cold recovery reads one head, up to one commit and one base,
and at most 16 deltas. A failed rebuild can make a flush at the limit
return an error while the writes remain pending. Set
`async_compaction = false` for inline compaction. This writes a base in
the batch that would reach the threshold and avoids the worker's GETs.

Leave `cache_bytes` unset to keep every nonzero block in memory. Set it
to at least 4096 to limit each tree to `cache_bytes / 4096` resident
blocks, rounded down. `residentBlocks()` counts the foreground slots in
use. The least recently used block spills to a private, immediately
unlinked file under `/tmp`. A read verifies the spilled block against
its leaf hash. Plan space for the spill file even after discards.
On tmpfs, spilled pages still use memory.

`liveBlocks()` counts visible nonzero blocks. A discard or an all-zero
write removes the block. Each group of 64 blocks with at least one live
block holds 2 KiB of leaf hashes. Hash maps can retain spare capacity.
The page digest table costs 32 bytes per group, including empty groups,
or 8 KiB for a 64 MiB volume. A nonzero write hashes one 4 KiB block.
`logicalDigest()` refreshes dirty pages and hashes the entire digest
table with the volume geometry. The cache budget excludes metadata,
pending operations and transfer buffers. During compaction the worker
has its own cache, sorted live addresses and a full sparse base buffer.
See [block residency and publication](decisions/0018-bounded-lru-cache-and-async-compaction.md).

Remote format version 2 uses the
[`MFRT` page tree](decisions/0017-sparse-remote-volume-and-merkle-digest.md).
Opening a version 1 head returns `Corrupt`. Use a fresh prefix for new
volumes. The local engine still uses its original logical digest.

On a lost publication reply, the writer checks the head and commit.
`Fenced` means ownership changed. `OutcomeUnknown` means the writer could
not confirm publication. If verification fails, the writer returns the
read or verification error. Stop using a failed writer that reports
`RecoveryRequired`. Never replay its pending changes on a fresh ETag.

Join all callers before `close()` or `abandon()`. Both consume the handle,
even when close returns an error. Both stop and join the worker. Close
flushes pending writes, publishes any ready base and releases ownership.
A fenced or uncertain close leaves the remote head alone. Abandon
discards local state without starting remote cleanup.

See [the remote head protocol](decisions/0015-remote-durable-flush-and-head-protocol.md)
for record layouts, publication order and failure handling.

## Qualification benchmarks

`mise run bench` builds in safety-checked optimized mode and runs both
suites. The default remote store runs in memory. Use `--json` to send
one report to stdout with a `local` object and a `remote` array, one
entry per worker count. An omitted suite gives `null` or an empty array.

```sh
mise run bench
mise run bench -- --suite local --dir /tmp --ops 2000
./zig-out/bin/millefeuille-bench --suite remote --delay-ms 25 \
    --workers 1,4,8,16 --remote-ops 64 --json > remote.json
```

### Local storage

Choose an existing parent directory on the filesystem you want to measure.
Check the mount first. On machines where `/tmp` uses tmpfs, the default run
measures memory-backed storage. The benchmark creates a private directory
named `millefeuille-bench-<24 hex digits>` under that parent. It checks
`bench-scratch.mf` against the generated name before removing its volumes
and directory, including on errors.

Each volume has 16,384 blocks of 4 KiB and 1 MiB segments. The default
`--ops 2000` sets the sequential write and read counts, random reads and
snapshot reads. Sequential write throughput includes the final flush.
Random FUA writes stop at 256 operations. Reads may hit the OS page cache.
Latency fields give nearest-rank percentiles and the maximum in microseconds.

The amplification run writes at least 1,024 blocks across 256 addresses,
then compacts partially live segments and collects garbage. Space
amplification divides file sizes by live logical bytes. Write amplification
divides the file bytes present just before collection, including metadata
and relocated records, by all logical bytes written in this run. This
measures the engine's on-disk footprint and excludes device-level writes
and repeated updates to the same metadata slots.

The snapshot run times the first write to each of 16 shared map pages,
checks the old data on snapshot reads and reports the net bytes freed by
deletion and collection. Recovery times cover `Volume.open` after a
checkpoint and again after at least 512 flushed writes across multiple
segments without another checkpoint. Both opens must reproduce the
pre-close logical digest. Digest checks run outside the timers.

### Remote group commit

Each level starts a fresh 1,024-block volume with background compaction
after 32 deltas. The defaults split 64 flushes across 1, 4, 8 and 16
workers per run. Each worker gets at least one flush and writes to its
own blocks. The mock adds 10 ms per request. Use `--delay-ms 0` to
disable the delay.

Wall time covers concurrent writes and flushes. Latency samples time
only `flush()`. The batch ratio counts flushes per published batch.
Request counts and uploaded bytes include background compaction during
the workload. They exclude creation, takeover and final cleanup. After
the workers finish, a new owner takes over and checks the last value
of every written block.

For live S3, set `R2_ACCESS_KEY_ID` and `R2_SECRET_ACCESS_KEY`, plus
`R2_SESSION_TOKEN` and `R2_REGION` if needed. The region defaults to `auto`.
Grant GET, conditional PUT and DELETE on the chosen prefix.

```sh
mise run bench -- --suite remote --s3-endpoint "$ENDPOINT" \
    --bucket "$BUCKET" --prefix lab/bench --timeout-ms 30000
```

Each worker count uses a fresh random subprefix. The benchmark tracks
keys before issuing PUTs so it can also delete objects after lost replies.
It attempts every remaining deletion on success or error and reports
failed cleanup on stderr with the affected prefix.

### Recorded qualification measurements

All runs below used Zig `0.17.1` (`-Doptimize=safe`) on Linux `x86_64` with an
Intel Core Ultra 9 288V. The local suite ran at three scales — Small (`2,000`
ops), Medium (`10,000` ops) and Huge (`25,000` ops = `100 MiB` overwritten
onto a `1 MiB` working set) — on both `/home` (`btrfs` on `/dev/nvme0n1p2`,
real disk `fdatasync`) and `/tmp` (`tmpfs`, memory-backed):

| Local tier (64 MiB volume) | Backend | Seq write IOPS (MiB/s) | Rand read IOPS (p50 µs) | Rand FUA p50 / p99 (ms) | Write amp | Space amp (before → after GC) | Compact + GC (ms) | Clean / dirty recovery (ms) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Small (`2,000` ops) | NVMe `btrfs` | 31,000 (121.1) | 503,540 (1.78) | 4.88 / 6.11 | 1.08× | 7.91× → 1.03× | 33.58 | 5.23 / 15.31 |
| Medium (`10,000` ops) | NVMe `btrfs` | 28,872 (112.8) | 404,958 (2.10) | 6.07 / 8.00 | 1.02× | 39.43× → 1.03× | 38.21 | 18.55 / 77.01 |
| Huge (`25,000` ops) | NVMe `btrfs` | 30,194 (117.9) | 573,087 (1.62) | 6.73 / 9.46 | 1.01× | 98.55× → 1.03× | 47.59 | 27.70 / 164.07 |
| Small (`2,000` ops) | `tmpfs` | 164,224 (641.5) | 630,268 (1.54) | 0.09 / 0.11 | 1.08× | 7.91× → 1.03× | 3.29 | 3.73 / 14.30 |
| Medium (`10,000` ops) | `tmpfs` | 157,050 (613.5) | 641,215 (1.50) | 0.41 / 0.48 | 1.02× | 39.43× → 1.03× | 4.19 | 14.91 / 69.49 |
| Huge (`25,000` ops) | `tmpfs` | 170,090 (664.4) | 592,648 (1.65) | 0.65 / 0.74 | 1.01× | 98.55× → 1.03× | 6.88 | 25.90 / 175.91 |

Across all three tiers, write amplification converged toward `1.01×`, compaction
plus GC collapsed up to `98.55×` dead-segment overhead back to `1.03×`,
snapshot creation took `8.2–9.6 ms` on NVMe (`33–39 µs` on `tmpfs`) with
`21–46 µs` first-write CoW p50, and every clean and dirty recovery matched the
pre-close logical BLAKE3 digest. The NVMe FUA column (`4.88–6.73 ms` p50)
reflects real `btrfs` `fdatasync` barriers, while buffered reads hit the OS
page cache (`1.5–2.1 µs` p50).

Concurrent multi-writer group-commit scaling (`millefeuille-bench --suite remote`,
`128` flushes per concurrency level) shows how batching amortizes object-store
latency and Class A PUT counts from `1` up to `32` workers on both the 25 ms
mock store and live Cloudflare R2 (`weur` bucket, European residential uplink).
Every level verified all `128` written blocks after a fresh-owner crash takeover:

| Store | Workers | Flushes | Wall time (s) | Flushes/s | Flush p50 / p99 (ms) | Batches | Batch ratio | PUTs / flush | List cost / 100k | Uploaded (KiB) |
| --- | ---: | ---: | ---: | ---: | --- | ---: | ---: | ---: | ---: | ---: |
| Mock (25 ms RTT) | 1 | 128 | 12.16 | 10.53 | 75.9 / 906.2 | 128 | 1.00× | 3.02 | $1.36 | 1,654.3 |
| Mock (25 ms RTT) | 4 | 128 | 5.34 | 23.97 | 150.2 / 956.0 | 60 | 2.13× | 1.41 | $0.64 | 985.5 |
| Mock (25 ms RTT) | 8 | 128 | 2.41 | 53.09 | 151.6 / 153.4 | 32 | 4.00× | 0.75 | $0.34 | 576.3 |
| Mock (25 ms RTT) | 16 | 128 | 1.20 | 106.61 | 152.2 / 155.2 | 16 | 8.00× | 0.38 | $0.17 | 532.5 |
| Mock (25 ms RTT) | 32 | 128 | 0.59 | 216.64 | 151.7 / 155.8 | 8 | 16.00× | 0.19 | $0.08 | 520.1 |
| Live R2 (`weur`) | 1 | 128 | 65.47 | 1.96 | 439.0 / 3,039.3 | 128 | 1.00× | 3.02 | $1.36 | 1,632.3 |
| Live R2 (`weur`) | 4 | 128 | 27.86 | 4.59 | 797.2 / 3,500.9 | 58 | 2.21× | 1.37 | $0.62 | 961.0 |
| Live R2 (`weur`) | 8 | 128 | 16.39 | 7.81 | 992.1 / 1,248.4 | 32 | 4.00× | 0.75 | $0.34 | 576.3 |
| Live R2 (`weur`) | 16 | 128 | 9.21 | 13.90 | 999.6 / 2,057.8 | 16 | 8.00× | 0.38 | $0.17 | 532.5 |
| Live R2 (`weur`) | 32 | 128 | 4.48 | 28.60 | 993.3 / 1,435.2 | 8 | 16.00× | 0.19 | $0.08 | 520.1 |

On live Cloudflare R2, moving from `1` to `32` concurrent writers increased
durable throughput **14.63×** (`1.96` → `28.60` flushes/s), cut Class A PUTs
**16.1×** (`3.02` → `0.1875` PUTs/flush, or `$1.36` → `$0.08` per 100,000
flushes at R2 list pricing), reduced wire uploads **3.14×** (`1,632` → `520`
KiB), and lowered `p99` latency compared to a single writer (`3,039` → `1,435`
ms) because fewer batches triggered fewer compaction cycles.

## SQLite and the wiped-disk drill

Run the drill with synthetic data on the in-memory conditional store.
The default run uses exclusive WAL, 40 inserts, five wipes, seed 1 and
1024 blocks (4 MiB). Each insert commits separately. The default compaction
threshold is eight deltas.

```sh
mise run wipe:drill
zig build -Doptimize=safe
./zig-out/bin/millefeuille-wipe-drill --mode delete --ops 20 --wipes 4
./zig-out/bin/millefeuille-wipe-drill --mode wal --ops 30 --wipes 5
```

Set `--seed` to replay the same values and wipe points with the same
operation and wipe counts. Set `--wipes` between zero and `--ops`.
The last wipe follows the final insert. With zero wipes, the drill
checks only the open database. Use `--blocks` and `--compact-after` to
vary image size and recovery depth. The mock accepts `--delay-ms` to add
latency to each store operation during the workload.

By default, `--payload-bytes 0` stores only the integer ID and value.
Set a positive size to add an index on `value` and a BLOB of that many
bytes to every row. The drill generates the bytes from the seeded row
value, so payload size leaves the wipe schedule unchanged. To exercise
indexed 4 KiB rows on a 64 MiB volume, run

```sh
./zig-out/bin/millefeuille-wipe-drill --mode wal --ops 200 --wipes 5 \
  --seed 1 --blocks 16384 --payload-bytes 4096
```

Use `--cache-bytes 4194304` for a 4 MiB block cache per tree. Add
`--sync-compaction` to measure inline compaction with the same schedule.

Each wipe disables writes during SQLite close, abandons the local
image and any spill file, then checks the contents of
`wipe-scratch.mf` before removing the marker and its empty private
`/tmp/millefeuille-wipe-<24 hex digits>` directory. Only the store and
the expected rows survive in the process. A new writer takes over,
reopens SQLite and runs `PRAGMA integrity_check`. It compares each row's
ID, value and payload bytes. Any discrepancy fails the drill.

Each `cold_us` covers takeover through SQLite open and configuration.
Verification runs afterward. Commit latency and TPS cover the timed
autocommit inserts, excluding payload generation, binding, setup, wipes
and verification. The summary gives commit p50, p95, p99 and maximum in
microseconds. `live_blocks` counts nonzero volume blocks at the end of the
run, including SQLite metadata and journal or WAL blocks.
`resident_blocks` counts those still in the foreground cache.
`cache_hits`, `cache_misses` and `cache_evictions` sum foreground cache
activity across restarts, including recovery. These counters stay zero
with an unbounded image. `compactions` counts published bases.
`cold_us_p50` and `cold_us_max` summarize the restarts and both read zero with
`--wipes 0`. The request counts include setup, recovery and cleanup.
Byte totals count object bodies. The mock measures local execution and
any requested delay.

### Live Cloudflare R2 verification and wiped-disk drills

The S3 client (`std.http.Client` + TLS + SigV4) and SQLite wiped-disk drills
were run against an ephemeral Cloudflare R2 bucket (`weur` location hint,
European residential uplink, Zig `0.17.1` safe mode, SQLite `3.55.0`). All
objects and the bucket were deleted afterward.

First, `millefeuille-wipe-drill --probe-s3` verified every conditional-write
precondition required by the head protocol (`4` PUTs, `2` GETs, `1` DELETE):

| Probe step | Expected result | Measured latency (ms) |
| --- | --- | ---: |
| `PutObject` with `If-None-Match: *` (create) | `200 OK` + ETag | 550.6 |
| `PutObject` with `If-None-Match: *` (duplicate) | `412 Precondition Failed` | 104.3 |
| `GetObject` + ETag verification | `200 OK`, body & ETag match | 350.8 |
| `PutObject` with stale `If-Match` | `412 Precondition Failed` | 97.2 |
| `PutObject` with current `If-Match` (CAS advance) | `200 OK`, new ETag | 310.2 |
| `DeleteObject` + post-delete `404` check | `204` / `404` | 98.0 |

Rejected preconditions (`412`) returned in ~97–104 ms while durable conditional
writes (`If-Match` CAS) took ~310 ms, reflecting R2's durable write path from a
residential link; the initial `If-None-Match: *` create also includes DNS/TLS
setup.

Next, wiped-disk SQLite drills ran against live Cloudflare R2 on a 64 MiB
sparse volume (`blocks=16384`, `seed=1`, background compaction enabled) across
Small, Medium and Huge scales plus a `DELETE + EXTRA` baseline. Every wipe
deleted the local directory, took over from a fresh owner, passed
`PRAGMA integrity_check`, and matched every acknowledged row and payload byte
with zero data loss:

| Live R2 tier (`weur`, 64 MiB) | Mode & payload | Rows | Wipes | Lost | Live / res. blocks | Cache evictions | Commit p50 / p95 / p99 / max (ms) | TPS | Cold p50 / max (s) | PUT / GET / DELETE |
| --- | --- | ---: | ---: | ---: | ---: | ---: | --- | ---: | ---: | --- |
| Baseline | `DELETE + EXTRA`, 0 B | 10 | 2 | 0 | 4 / 4 | 0 | 1904.9 / 3678.7 / 3678.7 / 3678.7 | 0.47 | 1.87 / 2.40 | 137 / 66 / 91 |
| Small | `WAL + FULL`, 0 B | 50 | 5 | 0 | 102 / 102 | 0 | 504.0 / 994.6 / 3247.0 / 3247.0 | 1.67 | 2.51 / 3.33 | 173 / 161 / 113 |
| Medium | `WAL + FULL`, 4 KiB + idx, 4 MiB cache | 200 | 10 | 0 | 1235 / 1024 | 459 | 475.9 / 908.7 / 3972.5 / 4252.4 | 1.65 | 4.31 / 6.69 | 646 / 483 / 427 |
| Huge | `WAL + FULL`, 8 KiB + idx, 4 MiB cache | 500 | 15 | 0 | 2060 / 1024 | 12,414 | 491.4 / 906.2 / 4045.9 / 7867.6 | 1.59 | 5.53 / 8.43 | 1575 / 1073 / 1045 |

Key observations across the Small, Medium and Huge live R2 runs:

- Switching from `DELETE + EXTRA` (`4` remote flushes/commit) to exclusive
  `WAL + FULL` (`1` remote flush/commit) cut live R2 commit p50 by **~4×**.
- Growing the live database **20×** from `102` blocks (~408 KiB) to `2,060`
  blocks (~8.0 MiB, twice the `4 MiB` cache cap) with `12,414` evictions and
  `4,120` spill reloads kept commit `p50` (`476–504 ms`) and `p95`
  (`906–995 ms`) nearly flat because sparse `BlockTree` delta commits touch
  only modified pages and network RTT dominates.
- Cold-start time grows with compacted base size (`2.51 s` p50 at ~408 KiB →
  `5.53 s` p50 at ~8.0 MiB over a residential uplink), and `p99` latency
  (`3.2–4.0 s`) reflects commits that overlap background compaction cleanup.

#### Live Cloudflare R2 ephemeral container shootout (Millefeuille vs. Litestream)

Running inside ephemeral `archlinux:base` containers (no persistent data
volume, `docker rm -f` hard kills on the exact `seed=1` 5-wipe schedule at rows
`9, 10, 20, 37, 40`) against the **same live Cloudflare R2 (`weur`) bucket**
compares synchronous conditional-PUT durability against default Litestream
`v0.5.20` (`sync-interval: 1s`, asynchronous by design):

| Engine (ephemeral container → live R2 `weur`) | Schedule | Acknowledged | Recovered | Lost | Integrity | Commit p50 (ms) | Cold restore (s) |
| --- | --- | ---: | ---: | ---: | --- | ---: | ---: |
| Millefeuille (`WAL + FULL`, 64 MiB) | 40 ops, 5 wipes | 40 | 40 | **0** | ok | 534.8 | 2.86 (p50) |
| Default Litestream `v0.5.20` (async `1s`, burst) | 40 ops, 5 wipes | 40 | 0 | **40** | no replica | local disk | 3.20 |
| Default Litestream `v0.5.20` (async `1s`, 200 ms pace) | 40 ops, 5 wipes | 40 | 29 | **11** | ok | local disk | 1.83 |

In the burst run, every short-lived container committed and was killed before
Litestream's default 1-second async upload window completed. Under 200 ms
pacing (5 TPS), Litestream recovered 29 rows and lost 11 in-flight rows at the
kill boundaries (`11/40`, matching the earlier local S3 container test).
Millefeuille paid ~535 ms per unbatched single-writer commit over the network
and lost zero acknowledged rows.

#### Positioning and tradeoffs vs. popular alternatives

- **Litestream (`v0.5`):** Wins on single-writer local latency (`< 1 ms` local
  WAL) when losing the last ~1 s of commits on a hard kill is acceptable;
  Millefeuille wins when `RPO = 0` and strict conditional-PUT single-writer
  fencing are required on ephemeral disks.
- **Cloudflare D1 / Durable Objects SQLite:** Faster and simpler inside pure
  Cloudflare Workers (`1–15 ms`, managed storage up to 10 GB per DB/DO), but
  tied to Cloudflare's runtime API. Millefeuille gives standard Linux
  containers (including Cloudflare Containers, whose local disks wipe on sleep)
  real `libsqlite3` and block-volume semantics directly over any S3/R2 bucket.
- **Turso (libSQL) Embedded Replicas:** Wins on microsecond local reads and
  managed global syncing, at the cost of a remote primary/control plane and
  eventual local read consistency. Millefeuille requires no database server or
  coordinator outside the object store.
- **SlateDB:** Shares the same object-native conditional-PUT + compaction
  philosophy (`RPO = 0`, group commit to amortize S3/R2 latency and PUT cost),
  targeting an embedded KV LSM engine in Rust rather than a 4 KiB block volume
  and SQLite VFS in Zig.
- **R2 FUSE mounts (`s3fs` / Sandbox mount):** Useful for files and artifacts,
  but unsafe and slow for SQLite random page writes and `fsync` barriers.

### Background compaction on a 64 MiB volume

This comparison used Zig 0.17.1 in safe mode on Linux x86_64 with an
Intel Core Ultra 9 288V. Each run committed 2,500 indexed rows in
exclusive WAL mode. All eight restarts passed integrity and byte checks.
No acknowledged rows were lost. The final image held 6,199 live blocks.

```sh
./zig-out/bin/millefeuille-wipe-drill --mock --mode wal --ops 2500 --wipes 8 \
  --seed 1 --blocks 16384 --payload-bytes 8192 --compact-after 32
```

The delay column gives the mock delay per operation in milliseconds.
Only the 4 MiB run set a cache limit.

| Mode | Threshold | Delay | Commit p50 / p95 / p99 / max (µs) | TPS | Cold p50 / max (µs) | Bases published | PUT / GET / DELETE |
| --- | ---: | ---: | --- | ---: | --- | ---: | --- |
| Inline | 32 | 0 | 175 / 617 / 20870 / 28095 | 1336.67 | 21993 / 28696 | 79 | 7662 / 120 / 5103 |
| Async | 32 | 0 | 210 / 2336 / 32846 / 53711 | 901.23 | 24095 / 52134 | 74 | 7736 / 2980 / 5177 |
| Async (4 MiB) | 32 | 0 | 224 / 2320 / 38069 / 62832 | 796.34 | 24536 / 33731 | 74 | 7736 / 2980 / 5177 |
| Inline | 96 | 0 | 194 / 413 / 8804 / 29569 | 2275.17 | 25817 / 31648 | 26 | 7662 / 440 / 5103 |
| Async | 96 | 0 | 238 / 386 / 4503 / 57374 | 1952.56 | 33515 / 38387 | 22 | 7684 / 3683 / 5125 |
| Inline | 32 | 1 | 3927 / 4641 / 78023 / 90261 | 160.27 | 47293 / 67561 | 79 | 7662 / 120 / 5103 |
| Async | 32 | 1 | 3837 / 10280 / 43135 / 212889 | 179.47 | 82415 / 125952 | 75 | 7739 / 3102 / 5180 |

At 32 deltas without delay, the writer can reach the 64-delta limit
before the worker finishes replay. Background compaction raised p99
in that run. With a 1 ms delay or a threshold of 96, p99 fell. Each
rebuild still costs extra GETs, and deleting superseded objects after
publication still takes time in the foreground.

The 4 MiB run ended with 1,024 resident blocks, 65,402 hits,
51,455 misses and 82,734 evictions. This host used tmpfs for
`/tmp`. The drill verified the slot limit and recovery with spill. It did
not measure physical disk performance or total process memory.

### Earlier inline compaction measurements on a 64 MiB sparse volume

Both runs used the in-memory mock with no delay, 16,384 blocks, five
wipes, seed 1 and compaction every eight batches. Each restart passed
integrity and row checks. The host ran Linux x86_64 on an Intel Core
Ultra 9 288V with Zig 0.17.1 in safe mode and SQLite 3.55.0.

| Rows | Payload bytes | Lost | Live blocks | Commit batches | Commit p50 / p95 / p99 / max (µs) | TPS | Cold p50 / max (µs) | PUT / GET / DELETE |
| ---: | ---: | ---: | ---: | ---: | --- | ---: | --- | --- |
| 40 | 0 | 0 | 82 | 40 | 351 / 729 / 890 / 890 | 2393.80 | 1442 / 2884 | 141 / 36 / 91 |
| 200 | 4096 | 0 | 1234 | 203 | 409 / 4120 / 5057 / 5824 | 1083.81 | 8164 / 10606 | 633 / 25 / 419 |

The second run also maintained the index on `value`. SQLite can issue
extra syncs during a WAL checkpoint, so commit batches can exceed the
row count.

#### Sparse scaling, larger indexed DBs, and simulated R2 RTT (format v2)

Varying `--blocks` on the local mock (exclusive WAL, 40 inserts, 5 wipes,
seed 1, `compact_after=8`) shows that sparse `BlockTree` + incremental
Merkle hashing removes the dense volume-size penalty (at 64 MiB, commit
p50 dropped from 15.1 ms in format v1 to 0.21 ms in format v2):

| Volume size | Blocks | Lost | Live blocks | Commit p50 / p95 / p99 (µs) | TPS | Cold p50 / max (µs) | Cold GETs |
| --- | ---: | ---: | ---: | --- | ---: | --- | --- |
| 1 MiB | 256 | 0 | 81 | 102 / 367 / 469 | 6902.52 | 487 / 876 | 4–10 |
| 4 MiB | 1024 | 0 | 82 | 129 / 385 / 660 | 5696.58 | 799 / 1262 | 4–10 |
| 16 MiB | 4096 | 0 | 82 | 153 / 375 / 652 | 5206.45 | 762 / 1149 | 4–10 |
| 64 MiB | 16384 | 0 | 82 | 210 / 413 / 567 | 4118.31 | 968 / 1363 | 4–10 |

Larger indexed workloads on 64 MiB and 128 MiB sparse volumes (`PRAGMA
integrity_check = ok` and exact payload verification on every restart).
With `compact_after=32`, compaction fires on ~3% of batches, keeping both
p50 and p95 below 0.65 ms while isolating base-encoding cost to p99:

| Volume | Rows | Payload | Compact after | Wipes | Live blocks (~MiB) | Lost | Commit p50 / p95 / p99 / max (µs) | TPS | Cold p50 / max (µs) | PUT / GET / DELETE |
| --- | ---: | ---: | ---: | ---: | --- | ---: | --- | ---: | --- | --- |
| 64 MiB | 250 | 4096 | 16 | 5 | 1242 (~5.0 MiB) | 0 | 291 / 2927 / 6218 / 6732 | 1674.83 | 8707 / 10793 | 789 / 60 / 523 |
| 64 MiB | 1000 | 4096 | 16 | 5 | 2109 (~8.4 MiB) | 0 | 170 / 5708 / 8200 / 11231 | 1541.45 | 13708 / 15947 | 3069 / 62 / 2043 |
| 64 MiB | 1000 | 8192 | 16 | 5 | 3094 (~12.4 MiB) | 0 | 222 / 9978 / 12852 / 20485 | 1057.03 | 17752 / 18635 | 3078 / 42 / 2049 |
| 64 MiB | 5000 | 0 | 32 | 10 | 1032 (~4.1 MiB) | 0 | 90 / 233 / 5525 / 10829 | 3550.28 | 8908 / 11632 | 15116 / 154 / 10071 |
| 64 MiB | 2500 | 8192 | 32 | 8 | 6192 (~24.8 MiB) | 0 | 185 / 513 / 20975 / 28997 | 1279.56 | 29717 / 36662 | 7662 / 123 / 5103 |
| 128 MiB | 2000 | 8192 | 32 | 8 | 5164 (~20.7 MiB) | 0 | 186 / 635 / 18155 / 26458 | 1381.47 | 19686 / 32162 | 6135 / 183 / 4085 |

Adding `--delay-ms 25` on a 64 MiB sparse volume (`compact_after=8`) shows
that network RTT dominates over local hashing:

| Mode (64 MiB, 25 ms mock RTT) | Rows | Payload | Wipes | Lost | Batches | Commit p50 / p95 / p99 (ms) | TPS | Cold p50 / max (ms) | PUT / GET / DELETE |
| --- | ---: | ---: | ---: | ---: | ---: | --- | ---: | --- | --- |
| DELETE + EXTRA | 10 | 0 | 2 | 0 | 40 | 307.5 / 508.6 / 508.6 | 2.47 | 101.7 / 204.1 | 135 / 10 / 89 |
| Exclusive WAL + FULL | 20 | 0 | 3 | 0 | 20 | 77.1 / 278.7 / 279.0 | 9.42 | 231.3 / 256.3 | 79 / 21 / 51 |
| Exclusive WAL + FULL | 20 | 4096 | 3 | 0 | 20 | 77.3 / 278.9 / 280.5 | 9.39 | 258.3 / 285.6 | 82 / 24 / 53 |

#### Estimated R2 request cost per 100,000 commits

These estimates cover inline compaction. Each published batch issues
3 Class A PUTs (payload, commit record and conditional `head` update).
Background compaction adds a PUT per uploaded base and GETs for the
previous base and each input delta. Publishing a ready base during
close without pending writes adds two PUTs for the commit and head.
At Cloudflare R2 list pricing beyond the monthly free tier (1M Class A PUTs
at $4.50/M, 10M Class B GETs at $0.36/M, DELETEs and egress $0):

- **Exclusive WAL + FULL (1 batch/commit):** 300,000 PUTs per 100k single-writer
  commits ($0 within free tier, $1.35 at list price). Group-committing `N`
  concurrent callers divides PUTs by `N`.
- **DELETE + EXTRA (4 batches/commit):** 1,200,000 PUTs per 100k single-writer
  commits ($5.40 at list price).
- **Cold starts (`4–17` GETs each):** 10,000 restarts use 40k–170k GETs
  ($0 within free tier, $0.01–$0.06 at list price).

### Earlier measurements with remote format version 1

The following measurements used the original full-image digest on Linux
x86_64 with Zig 0.17.1 in safe mode and SQLite 3.55.0. The first two runs
used the default 4 MiB volume, seed 1 and no mock delay. Each
restart passed integrity and row checks. Timings depend on the host.

| Mode | Rows | Wipes | Lost | Commit batches | Commit p50 / p95 / max (µs) | TPS | Cold start (µs) | PUT / GET / DELETE |
| --- | ---: | ---: | ---: | ---: | --- | ---: | --- | --- |
| DELETE + EXTRA | 20 | 4 | 0 | 80 | 4436 / 5148 / 6330 | 216.65 | 1588–1999 | 257 / 20 / 169 |
| Exclusive WAL + FULL | 30 | 5 | 0 | 30 | 1075 / 2032 / 2216 | 819.29 | 1744–1961 | 111 / 30 / 71 |

#### Cold-start scaling, simulated R2 RTT, and container comparison

Varying `--blocks` on the local mock (exclusive WAL, 40 inserts, 5 wipes,
seed 1, `compact_after=8`) shows full-image BLAKE3 hashing scaling with
volume size while cold-start GET count stays bounded (`4–10` GETs):

| Volume size | Blocks | Lost | Commit p50 / p95 (µs) | TPS | Cold start (µs) | Cold GETs | PUT / GET / DELETE |
| --- | ---: | ---: | --- | ---: | --- | --- | --- |
| 1 MiB | 256 | 0 | 487 / 1321 | 1702.81 | 858–1461 | 4–10 | 141 / 36 / 91 |
| 4 MiB | 1024 | 0 | 1050 / 2082 | 830.46 | 1871–2012 | 4–10 | 141 / 36 / 91 |
| 16 MiB | 4096 | 0 | 4057 / 7654 | 216.06 | 5239–5733 | 4–10 | 141 / 36 / 91 |

Adding `--delay-ms 25` to model a 25 ms per-request R2 round trip on a
4 MiB volume highlights the cost of SQLite's four sequential syncs in
DELETE mode versus one sync in exclusive WAL:

| Mode (25 ms mock RTT) | Rows | Wipes | Lost | Commit batches | Commit p50 / p95 (ms) | TPS | Cold start (ms) | PUT / GET / DELETE |
| --- | ---: | ---: | ---: | ---: | --- | ---: | --- | --- |
| DELETE + EXTRA | 10 | 2 | 0 | 40 | 335.5 / 541.6 | 2.36 | 108.2–214.4 | 135 / 10 / 89 |
| Exclusive WAL + FULL | 20 | 3 | 0 | 20 | 80.2 / 284.8 | 9.12 | 134.2–260.6 | 79 / 21 / 51 |

Repeating the drill inside ephemeral Docker containers (`archlinux:base`,
`--rm`, no persistent data mount) over a precondition-enforcing HTTP SigV4
S3 endpoint, and running default Litestream v0.5.20 (`sync-interval: 1s`,
asynchronous by design) inside ephemeral containers across the exact same
`seed=1` wipe points (`9, 10, 20, 37, 40`) with `docker rm -f` hard kills
and fresh-container `litestream restore`:

| Engine (ephemeral container) | Schedule | Acknowledged | Recovered | Lost | Integrity | Commit p50 (ms) | TPS |
| --- | --- | ---: | ---: | ---: | --- | ---: | ---: |
| Millefeuille (`DELETE + EXTRA`, HTTP S3) | 20 ops, 4 wipes | 20 | 20 | **0** | ok | 29.00 | 33.74 |
| Millefeuille (`WAL + FULL`, HTTP S3) | 40 ops, 5 wipes | 40 | 40 | **0** | ok | 7.22 | 114.35 |
| Default Litestream v0.5.20 (async `1s`, burst) | 40 ops, 5 wipes | 40 | 4 | **36** | ok | local disk | — |
| Default Litestream v0.5.20 (async `1s`, 200 ms pace) | 40 ops, 5 wipes | 40 | 29 | **11** | ok | local disk | — |

### Target container limits (Cloudflare Containers)

Documented Cloudflare Containers limits relevant to sizing remote volumes:

- **Instance tiers:** `lite` (1/16 vCPU, 256 MiB RAM, 2 GB disk) through
  `standard-4` (4 vCPU, 12 GiB RAM, 20 GB disk); custom caps are 4 vCPU,
  12 GiB RAM, and 20 GB disk (minimum 3 GiB RAM per vCPU, maximum 2 GB
  disk per 1 GiB RAM). Swap is disabled; OOM restarts the instance.
- **Ephemeral disk:** local disk contents are discarded when an instance
  sleeps or stops, and restarts begin from a fresh image filesystem.
- **R2 access:** containers reach R2 over standard S3-compatible HTTPS APIs
  (with zero egress fees) rather than requiring `/dev/fuse` privileges.

### Probing an S3 endpoint

For a provider measurement, use a dedicated test bucket and credentials
that allow GET, PUT and DELETE. Set `R2_ACCESS_KEY_ID` and
`R2_SECRET_ACCESS_KEY`, optionally `R2_SESSION_TOKEN` and `R2_REGION`.

Run `--probe-s3` on its own to check conditional writes before the SQLite
drill. It requires `--s3-endpoint`, `--bucket` and `--prefix`. In a random
subprefix it creates one key with `If-None-Match: *`, checks that a
duplicate fails, then reads back the bytes and ETag. It checks that a
stale `If-Match` fails and the current ETag allows an update with a new
ETag. Finally it deletes the key and requires a subsequent GET to return
object not found. The probe prints six request timings in microseconds.
It attempts cleanup even on failure or with `--keep-objects`.

```sh
./zig-out/bin/millefeuille-wipe-drill --probe-s3 \
  --s3-endpoint "https://$R2_ACCOUNT_ID.r2.cloudflarestorage.com" \
  --bucket "$R2_BUCKET" --prefix lab/wipes --timeout-ms 10000

./zig-out/bin/millefeuille-wipe-drill --mode wal --ops 30 --wipes 5 \
  --s3-endpoint "https://$R2_ACCOUNT_ID.r2.cloudflarestorage.com" \
  --bucket "$R2_BUCKET" --prefix lab/wipes --timeout-ms 10000
```

The drill prints a unique subprefix, records keys before PUT and tries
to delete outstanding objects even when a request fails. Cleanup errors
fail the run. Check the printed prefix if cleanup fails or the process
is interrupted. Use `--keep-objects` to skip final cleanup for a SQLite
run. Normal remote compaction still removes obsolete objects.

### Using the VFS

Import the `sqlite` module separately from `millefeuille`. Register a
stable `var vfs: sqlite = undefined` with
`try vfs.register(remote, "my-vfs")`. Keep the registration name and VFS
alive at stable addresses. Give the VFS exclusive use of the remote
volume. Call `try vfs.open("db", .wal_exclusive)` for exclusive WAL with
FULL sync or use `.delete_extra` for a rollback journal with EXTRA sync.
Use one connection and one caller at a time. Leave room for SQLite's
journal suffixes within the 255-byte filename limit.

Finalize statements before closing. For a clean shutdown call
`sqlite.close(db)`, `vfs.unregister()` and `try remote.close()` in order.
After a failed publication, call `vfs.abandon(db)` instead. It consumes
the connection, registration and remote handle. Recover through takeover
after the old writer has stopped. A failed COMMIT can have an uncertain
outcome. Check recovered application state before retrying.

Run `zig build test-sqlite` for the focused recovery and drill tests.
See [the SQLite file format and commit boundaries](decisions/0016-sqlite-vfs-and-wiped-disk-drill.md).

## Snapshots

`createSnapshot()` flushes writes, seals the active segment, rotates and
publishes an immutable map. It returns a positive `SnapshotId`. At 16
active snapshots it returns `TooManySnapshots`. Use `snapshotCount()` for
the count. Pass a `[types.max_snapshots]types.SnapshotId` buffer to
`snapshotIds` to get the active IDs in ascending order.

`readSnapshot(id, block_id, out)` verifies the referenced record and returns
zeroes for an unmapped block. `snapshotLogicalDigest(id)` hashes the frozen
block contents. `deleteSnapshot(id)` flushes pending writes and commits the
removal before freeing the map and unlinking its file. Deleted IDs stay
retired across restarts. A missing ID returns `SnapshotNotFound`.

After a failed sync, reopen and list the IDs to determine whether the
catalog changed. A flush can survive even if the snapshot operation did
not finish. Recovery removes unreferenced snapshot files. It keeps older
segments because a remaining snapshot can still reference them.

## Compaction and garbage collection

`beginCompaction(null)` selects the sealed segment with the most dead
record bytes among those with live blocks. It returns false if none needs
compaction. Pass a segment ID to select a specific sealed source.

Call `stepCompaction()` until it returns `.finished`. A `.copied` step
stages one verified block. The next step returns `.relocated` after a
fresh sequenced append or `.skipped_stale` if a write or discard won.
The final step checkpoints the live map. `finishCompaction()` runs the
remaining steps. `abortCompaction()` drops staged work. It leaves completed
appends in the log.

Hold an `acquireReadPin()` token while using previously obtained segment
locations. Call `releaseReadPin(token)` when done. The pin protects the
original live and snapshot segments and the replay range across rotations,
snapshot deletion and checkpoints. Closing releases all pins.

`planGc(allocator)` returns sorted reclaimable segment and checkpoint IDs
and their total bytes. Call `deinit()` on the plan. `collectGarbage(allocator)`
recomputes eligibility, unlinks those files and syncs the directory. GC
retains the selected checkpoint's references until the next checkpoint.
Run GC explicitly to reclaim superseded checkpoints.

## Capacity

Set `Lab.Geometry.capacity_bytes` at initialization. Zero is unbounded.
Use `Capacity.minRequiredCapacity(geometry)` for the minimum. The reserve
covers two maximum segments and two fully populated checkpoints.

`capacityStatus()` reports file lengths for segments, metadata and temporary
files. Snapshot-pinned data counts until GC unlinks it. The low-space and
hard-refusal thresholds are 80% and 90%, each capped at capacity minus
reserve. Bounded volumes scan the directory for each admission check.

A write, discard, FUA or snapshot creation can return `NoSpaceLeft` before
the current usage reaches the threshold if the operation would cross it.
A projected refusal leaves the volume healthy. Use the reserve to checkpoint,
delete snapshots or finish compaction, then collect garbage. Maintenance
also refuses growth past the full limit.

## Local node and Unix client

`Node.init(allocator, io, volume, config)` borrows an open volume and
returns an owned node pointer. Supply a threaded `std.Io` and keep the
volume, allocator, storage and I/O implementation alive. Only the executor
may access the volume until shutdown finishes. Set `config.socket_path`
to a free pathname in a private directory. An existing path fails the
bind. Omit the path for direct submissions only.

The defaults are 32 in-flight requests and eight socket workers. Use
`max_in_flight` and `max_connections` to change them. Extra connections
close immediately. A full queue returns `QueueFull` before admission.
`node.submit(operation, timeout_ns)` copies the operation, including write
data, and returns a `Protocol.Result`. Pass `null` to wait indefinitely.

`NodeClient.connect(path)` opens a synchronous client. Use one caller per
connection. It supports live and snapshot reads, writes, FUA, discard,
flush, snapshot creation, deletion and listing, status and shutdown.
Set `client.timeout_ns` or use `client.call(operation, timeout_ns)` for a
single receive deadline. Call `client.close()` when done.

`OutcomeUnknown` ends the wait. The executor still owns admitted work.
A socket timeout closes the client to prevent a late reply from reaching
the next request. Reconnect and check state before retrying a mutation.

`client.shutdown()` acknowledges the start of shutdown. The owner can wait
for that signal with `node.waitForShutdown()` or initiate it locally with
`node.initiateShutdown()`. Call `node.shutdown()` to drain and join, then
`node.deinit()` to free the node. Calling `deinit()` directly also drains
and joins. Stop external submitters before freeing the node. Close the
volume last. Flush before shutdown if ordinary writes must survive restart.

The socket tests use private temporary directories and pause real file
syncs to exercise timeouts, saturation, disconnects and shutdown. See
[the wire format](decisions/0007-local-node-protocol-and-workers.md) for
field offsets, operation tags and result codes.

## Running the node and NBD export

`zig build` installs `zig-out/bin/millefeuille-node`. To create a volume
with the specimen defaults, start in a private, empty directory. Use
synthetic data. Anyone who can access the sockets can change the volume.

```sh
lab=$(mktemp -d)
zig-out/bin/millefeuille-node --dir "$lab" --init \
  --socket "$lab/node.sock" --nbd-socket "$lab/nbd.sock"
```

For a restart use the same directory and omit `--init`. Supply either
socket or both. The NBD export name defaults to the empty string.
Use `--export-name NAME` to change it. With `--init`, the optional
`--blocks`, `--segment-bytes` and `--capacity-bytes` default to 16,384,
1,048,576 and 0 (unbounded). The node opens an existing directory
through the lab guard and refuses to initialize a nonempty directory.

An automation runner can pass an inherited writable descriptor with
`--ready-fd FD`. The process writes one `R` byte and closes the descriptor
once all requested listeners are ready. Stop the process with SIGINT,
SIGTERM or a binary shutdown request. Flush first to persist pending
ordinary writes.

The fixed-newstyle NBD endpoint exports the live volume. Clients must
use 4 KiB aligned reads, writes and trims between 4 KiB and 256 KiB.
It supports simple replies, flush and FUA. A multi-block write can
interleave with other clients and may have applied some blocks when
it fails. For embedded use, call `Nbd.init(allocator, node, config)`
with `socket_path` and optional `export_name` and `max_connections`.
Each of the eight default workers owns a 256 KiB buffer. Call
`server.deinit()` before freeing the node.

`zig build test` exercises negotiation, error replies, restart and
blocked I/O over real sockets. It also launches the CLI, waits for
readiness, checks that both protocols see the same blocks and verifies
all three shutdown paths. See [the NBD decision](decisions/0008-nbd-frontend.md).

## Observing a running node

Try `mise run demo` for a fresh, empty volume or `mise run demo:live`
to watch writes, flushes and rotating snapshots. Both start a private
node with a 4 MiB capacity limit and remove its directory on exit.
The live demo's writer waits 350 ms after each batch before flushing,
then waits 450 ms before the next batch. Watch the unflushed count rise
and return to zero. The writer stops when the volume refuses new writes.
Add `-- --once` to either task for a single text report.

Run `zig build` to install `millefeuille-tui`. Zig fetches libvaxis and
uucode on the first build. Use the node's binary socket from a second
terminal, substituting the path passed to `--socket`.

```sh
zig-out/bin/millefeuille-tui --socket "$lab/node.sock"
zig-out/bin/millefeuille-tui --socket "$lab/node.sock" --interval-ms 1000 --no-motion
zig-out/bin/millefeuille-tui --socket "$lab/node.sock" --theme light
zig-out/bin/millefeuille-tui --socket "$lab/node.sock" --once
```

The display shows health, write epoch, segments, checkpoint, in-flight
requests, read pins, capacity pressure, compaction progress and retained
snapshot IDs. Unflushed lag is the difference between the accepted and
durable sequences. The sparklines show how far each sequence advanced
over the last 64 polls, or fewer in a narrow window. Shading at the right
of the capacity bar marks the reserve. It can cause pressure before the
80% and 90% marks.

By default (`--theme auto`), the TUI selects Kanagawa Dragon on dark
terminals and Rosé Pine Dawn on light terminals using libvaxis color
scheme updates, OSC 11 background queries, or `COLORFGBG`. Pass
`--theme dark` or `--theme light` to force a palette. Both `mise run demo`
and `mise run demo:live` forward `--theme` (for example,
`mise run demo:live -- --theme light`).

Press `r` to refresh, `m` to toggle motion, `t` to switch between
Kanagawa Dragon and Rosé Pine Dawn, and `q` or Ctrl-C to quit.
Use `--no-motion` to start with animation off. The display waits for
events and draws once per batch. Turning motion off stops the 100 ms
animation clock. Polling and keyboard input continue.

The default poll interval is 100 ms. Set `--interval-ms` to 25 or more.
Each poll opens a Unix socket, requests `status` and asks for
`list_snapshots` only if the node reports snapshots. The TUI allows
500 ms for the whole poll and closes the socket before waiting again.
A failed poll shows `DISCONNECTED` and retries on the next interval.
Use `--once` without a terminal to print one report. It exits with 0 on
a complete observation, 1 on a failed poll and 2 for invalid arguments.

Upgrade the node and clients that request status together. The
[extended status reply](decisions/0014-readonly-tui.md) is 128 bytes.

## Checking NBD interoperability

Install `fio` with its NBD engine and the `nbdinfo` and `nbdcopy` tools.
On Ubuntu, install the `fio` and `libnbd-bin` packages. Run the harness
as an ordinary user from the repository root.

```sh
zig build -Doptimize=safe
./zig-out/bin/millefeuille-nbd-interop
```

The optional first argument selects the node executable. It defaults to
`./zig-out/bin/millefeuille-node`. The `mise run nbd:interop` task builds
and runs both programs. The `nbd-interop` CI job does the same on Ubuntu.

The Zig harness creates a private 4 MiB export, checks negotiated limits
and compares SHA-256 hashes across restarts. It verifies sequential and
random writes with CRC32C, then verifies the random data again on reopen.
After random trims, the Zig NBD client flushes and disconnects. The final
restart checks that each trimmed block reads as zero and every byte
outside the trimmed range stayed unchanged.

`zig build test` checks the JSON parsers and trim verification without
invoking the external tools.

`zig build test` also runs binary and NBD writers concurrently on separate
ranges and on the same four blocks. Binary replies give the sequence
numbers of their mutations. The single NBD writer fills the gaps in
request order, so the reference model can replay the actual ordering.
Both clients check every block after each restart. The binary client
also checks every snapshot. A separate test pauses a file sync with both
clients' FUA writes admitted, starts shutdown and verifies both writes
after recovery.

## Reference model and storage backends

`Reference.init` takes an allocator and a block count. The model stores
visible and durable images plus one full copy per active snapshot. Reads
see writes immediately. A flush copies the visible image to the durable
image. A crash restores the durable image and preserves snapshots.
`logicalDigest` hashes visible blocks in ascending address order with BLAKE3.

`PosixStorage.openLabDir` returns a caller-owned directory. It rejects
symlinks in any path component, parent traversal and non-directories.
`PosixStorage` borrows this directory. Use a temporary lab directory
with synthetic data. `Storage` accepts single file names and
returns caller-owned handles. Close them with `closeFile` and free the
array returned by `listDir` with the supplied allocator. The caller must
keep the backend alive while using its storage interface.

`SimStorage.init` takes an allocator and a seed. Every storage call advances
the step counter before the operation. Set `crash_at`, `tear_at`, or
`fail_sync_at` to an absolute step. A tear persists a prefix chosen by the
seed or by `tear_after_bytes`. A crash invalidates open handles and restores
the last synced directory. With `reorder_on_crash`, a seeded subset of
dirty 512-byte sectors also survives. `byte_limit` limits total file length.
`corrupt` flips bits on disk. Crash before reading to discard cached bytes.
Call `deinit` on the simulator and reference model when finished.

## Reproducing crashes

`zig build test` runs the unit tests, seeded simulations and a separate
Linux crash executable. Add `--summary all` to see both runners.

### Seeded simulation

The main suite runs seeds 0 through 63. Replay a failure on the same
revision with `zig run src/engine/dst.zig -- 147`, replacing 147 with the reported
seed. The command prints the I/O step count, durable sequence and logical
digest. The seed controls block contents, operation order, interruptions
and which dirty sectors survive a crash.

Between a compaction read and relocation, the driver can overwrite or
discard the block, flush, change snapshots, pin or release a reader, run
GC, abort or crash. The suite requires every action to occur. It checks
that stale candidates append nothing and that successful relocations
advance the sequence without changing the bytes. A pin counts as blocking
GC only if releasing it makes a protected segment eligible.

After every recovery the driver compares each live and snapshot block
and each logical digest with `Reference`. It compares full replay with the
live map until GC removes a segment, then requires `HistoryCompacted`.
The suite also checks lost replies, failed syncs, exhausted space and
corruption of acknowledged manifests, checkpoints, snapshot files and
relocated blocks.

The bounded suite runs seeds 0 through 15. Use
`zig run src/engine/dst.zig -- 7 --bounded` to replay one. These workloads keep
old blocks pinned by a snapshot, cross both watermarks and crash after
write refusal. Recovery must preserve the data and limit. Snapshot
deletion, compaction and GC must free enough space for another durable
write.

Separate tests interrupt snapshot creation, deletion, compaction and GC
at every I/O step. A geometry test uses the default 64 MiB volume.

Run `zig test src/root.zig --test-filter repl_dst.test` for the
replication tests. Seeds 0 through 23 shuffle packet loss, delayed
delivery, duplicates and lost replies. The suite also partitions the
link, restarts both ends, interrupts a baseline and replays traffic after
takeover. It checks logical images against `Reference` and sweeps crashes
and torn writes through follower flush and both resync transitions.
`zig build test` also exercises disconnects and recovery on Unix sockets.

Run `zig test src/root.zig --test-filter migration_test.test`
for the Unix socket migration and reverse replication test, 16 seeded
workloads and crashes at each authority and target I/O during commit.

Backup tests cover writes and snapshot deletion during upload, GC,
deduplication and restore on both storage backends. They interrupt each
manifest publication and restore I/O, remove and corrupt referenced
objects and inject allocation failures during capture and restore.

### Linux crash lab

The runner uses private directories under `/tmp`. It kills children after
data writes and syncs, after each manifest slot write and sync, and
between flush and reply. Snapshot cases stop during partial and complete
map writes, after file syncs, during publication and on either side of
unlink. The parent checks which roots survived and verifies orphan cleanup.

Other children die during compaction after a newer write wins, or at hard
capacity refusal. The parent reopens the volume, checks the retained views
and exercises reserve-funded maintenance. The runner also tests lock
release, an injected sync error and corruption of real files.

The parent reaps every child, checks that `SIGKILL` caused its death and
removes each directory. A process kill leaves the kernel page cache intact.
The simulator covers power loss, torn writes and sector reordering.

## Lab and segment lifecycle

Use `Lab.init` once in an empty directory. Supply a 16-byte volume ID.
Defaults give a 64 MiB volume with 1 MiB segments. Initialization locks
`lock.mf`, writes the checksummed `volume.mf` marker and syncs the file and
directory. `Lab.open` validates the marker and returns `VolumeLocked` if
another opener holds the lock. Use `Lab.unlink` for lab file removal.
It rechecks the marker before unlinking. Sync the directory to persist a
removal. Raw storage calls do not enforce volume policy.

Keep the lab at a stable address until all segments and scanners close.
`Segment.create` starts a new file with a positive ID. File names use
sixteen lowercase hexadecimal digits, as in `seg-0000000000000001.mf`.
Each append reserves space for the seal and rotates when needed. A seal
syncs the segment and its directory entry. Close the lab last to release
the lock.

`Segment.scan` takes an exclusive byte limit or `null` for the whole file.
Consume `next` through the end to verify any seal. `Record.decode` borrows
write payloads from the input buffer. `Segment.readBlock` copies data to
the caller only after checking the frame, sequence and block ID.

`BlockMap` uses one optional location per block. A discard clears the
location. `encode` returns caller-owned bytes with a BLAKE3 trailer.
`decode` requires the expected block count and segment size limit. Its
physical digest changes when a block moves.

`types.Frontiers` assigns a sequence on acceptance. Advance the OS-written
frontier after append and the durable frontier only after publication.

`Manifest.create` writes generation zero. `Manifest.open` selects a record
without changing the file. Verify its referenced data before calling
`repair`, then sync new data and directory entries before each `publish`.
Use `close` to release the manifest handle. A failed sync requires recovery
by verified rewrite or backup restore.

## Copy-on-write maps

`Volume` uses `CowMap` for live and snapshot roots. For standalone use,
create a map with `CowMap.init(allocator, block_count)` and call
`clone(allocator)` on it. Each clone shares populated pages of 1,024 blocks.
Call `deinit()` on each root in any order. Keep each allocator alive until
all roots sharing its pages have released them. Access related roots serially.

`compareAndRelocate(block, expected, replacement)` returns false if the
block is absent or its segment, offset or sequence changed. A failed
comparison leaves shared pages intact. Both maps produce identical
checkpoint bytes and physical digests.

`memoryStats()` counts the pointer table and private pages in
`exclusive_bytes`. The `total_referenced_bytes` field includes shared
pages, so adding it across roots counts some pages more than once.

### Clone and write measurements

Run `zig run -O safe src/engine/cow_map.zig`. This run used Zig 0.17.1 on an
Intel Core Ultra 9 288V running Linux x86_64. Each trial filled the map,
cloned it, then replaced one entry in the original. The byte counts cover
live allocation requests across all roots, counting shared pages once.
They exclude allocator rounding and stack space. Times are medians of
11 trials after one warm-up, measured with a monotonic clock. The clone
column covers the whole batch. Clock overhead matters for short writes.

| Volume | Map | Clones | Bytes after cloning | Bytes after write | Clone ns | Write ns |
|---|---|---:|---:|---:|---:|---:|
| 64 MiB | Flat | 0 | 524,288 | 524,288 | 0 | 20 |
| 64 MiB | COW | 0 | 524,928 | 524,928 | 0 | 15 |
| 64 MiB | Flat | 1 | 1,048,576 | 1,048,576 | 127,199 | 14 |
| 64 MiB | COW | 1 | 525,056 | 557,856 | 834 | 9,977 |
| 64 MiB | Flat | 16 | 8,912,896 | 8,912,896 | 2,219,359 | 14 |
| 64 MiB | COW | 16 | 526,976 | 559,776 | 13,251 | 8,736 |
| 1 GiB | Flat | 0 | 8,388,608 | 8,388,608 | 0 | 14 |
| 1 GiB | COW | 0 | 8,398,848 | 8,398,848 | 0 | 49 |
| 1 GiB | Flat | 1 | 16,777,216 | 16,777,216 | 1,172,548 | 14 |
| 1 GiB | COW | 1 | 8,400,896 | 8,433,696 | 3,918 | 10,266 |
| 1 GiB | Flat | 16 | 142,606,336 | 142,606,336 | 23,229,372 | 20 |
| 1 GiB | COW | 16 | 8,431,616 | 8,464,416 | 38,002 | 10,465 |

With 16 clones of the 1 GiB map, COW reduced the clone batch from 23.2 ms
to 38 µs. The next write took 10.5 µs to allocate and copy one 32,800-byte
page. Further writes to that private page need no copy.

## Core design contracts

- **Block geometry:** fixed 4 KiB blocks (`BlockId`-indexed core API).
- **Durability frontiers:** `Accepted` -> `OS-written` -> `Durable` (file
  `fsync`, parent directory `fsync` on creates/rotations/renames, and protected
  commit evidence). `FUA` provides monotonic prefix durability.
- **Recovery:** strict durable-frontier recovery. Uncommitted tail bytes past
  committed extents are discarded; corrupt acknowledged commit evidence or
  committed extents fail closed as `Corrupt`. Failed `fsync` enters
  `RecoveryRequired`.
- **Checksums:** CRC32C for record/header/block framing; BLAKE3 for
  checkpoint/snapshot roots, logical-state digests, and content-addressed
  objects.
- **I/O and testing:** pure synchronous core over a narrow positional-file and
  directory-sync interface, backed by Linux syscalls in production and a seeded
  fault-injecting disk simulator for deterministic simulation testing (DST).
- **Safety guard:** refuse block and character devices (`S_ISBLK`/`S_ISCHR`),
  require explicit volume initialization, and require a volume marker before
  opening or deleting files in a directory.

## Decision records

[0001. Keep four copies of the committed frontier](decisions/0001-commit-evidence.md)

[0002. Reserve space for a segment seal and encode mapped blocks in order](decisions/0002-segment-framing-and-map-encoding.md)

[0003. Start checkpoint replay at a fresh segment](decisions/0003-checkpoint-recovery.md)

[0004. Share map pages across clones](decisions/0004-copy-on-write-map-pages.md)

[0005. Publish snapshots through the checkpoint catalog](decisions/0005-snapshots-and-root-catalog.md)

[0006. Relocate live blocks before reclaiming sealed segments](decisions/0006-compaction-gc-and-capacity.md)

[0007. Serialize volume requests on one bounded executor](decisions/0007-local-node-protocol-and-workers.md)

[0008. Serve NBD through the local node](decisions/0008-nbd-frontend.md)

[0009. Persist write epochs and assign owners in the lab](decisions/0009-write-epochs-and-authority.md)

[0010. Replicate an ordered prefix and bound resync](decisions/0010-replication-and-resync.md)

[0011. Verify the live image and fence the source before promotion](decisions/0011-online-migration.md)

[0012. Pin backup images and publish verified restores last](decisions/0012-online-backup-and-restore.md)

[0013. Use the same backup contract for native S3 and the cf CLI](decisions/0013-r2-object-store.md)

[0014. Observe the node from a separate terminal client](decisions/0014-readonly-tui.md)

[0015. Publish remote flushes through one conditional head](decisions/0015-remote-durable-flush-and-head-protocol.md)

[0016. Publish SQLite files and their directory together](decisions/0016-sqlite-vfs-and-wiped-disk-drill.md)

[0017. Store nonzero remote blocks and hash pages incrementally](decisions/0017-sparse-remote-volume-and-merkle-digest.md)

[0018. Bound resident blocks and build remote bases in the background](decisions/0018-bounded-lru-cache-and-async-compaction.md)
