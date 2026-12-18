# Changelog

All notable changes to Millefeuille are documented here.

## [Unreleased]

## [1.1.0] - 2026-12-18

### Remote durability and R2 client

- `RemoteVolume.open` now verifies and replays the base and deltas before
  claiming `head`, so a failed or canceled takeover cannot fence an active
  writer. External delta replay fetches up to 8 objects concurrently.
- Compaction now triggers early when retained inline deltas cross 75% of the
  shared 256 KiB inline budget, avoiding external-delta spills under small and
  medium write streams. `close` skips launching a fresh compaction worker once
  drain begins.
- Separated internal compaction cancellation (`error.CompactionAborted`) from
  store cancellation (`error.Canceled`) with a bounded single retry, and
  stopped `reconcile` from latching `recovery_required` on transient
  reconciliation errors.
- Bounded block cache tracks per-block dirty state so clean LRU evictions skip
  writing to the spill file, and supports configurable spill directories via
  `TMPDIR`.
- The R2 S3 client uses `UNSIGNED-PAYLOAD` over `https://` (keeping SHA-256
  payload hashing on plaintext `http://`), drains bounded error and non-GET
  bodies up to 64 KiB to keep TLS connections alive, and validates timestamps
  and ETags strictly.
- Removed the obsolete Cloudflare CLI backup wrapper (`cf_r2.zig`) and its
  `--cf-bucket`/`--cf-bin` flags.

### SQLite VFS

- Added handle reference counting, unlink tracking and generation tags in the
  virtual file table to fix `SQLITE_OPEN_DELETEONCLOSE` aliasing across open
  handles.
- Added bounded 64-block dirty write coalescing with read-through, removed
  premature directory persistence on `xDelete` when `sync_dir` is zero, split
  `xLock`/`xUnlock`, enforced `SQLITE_OPEN_READONLY` on `xTruncate`, and
  switched teardown to `sqlite3_close_v2`.

### Local storage engine, replication and backup

- Hardened POSIX storage with `EINTR` retry loops, post-open `fstat` checks,
  staging-file cleanup on failed publish, and lock-before-read opening.
- Compacted `CowMap.Page` from 32,800 B to 24,608 B using a sentinel empty
  location, added sparse `CowMap` iteration and single-pass canonical encoding,
  buffered `Segment.Scanner` reads (32 KiB) with single-pass record CRC checks,
  and reused `BlockReader` handles during compaction and digest checks.
- `Primary.init` rejects directories carrying `replica.mf` unless opened
  through `initPromoted` during fenced migration. `ReplicaState.store` marks
  `recovery_required` on persist failures, `Authority` uses binary search, and
  `Backup.restore` verifies the live map before replacing local state.

### Node, TUI, tooling and verification

- Tightened Unix socket permissions (`0o600` before `bind`), added transient
  `accept4` backoff, unified `ppoll`-backed framed socket I/O with deadlines
  and stop wakeups, and made `Node.status` O(1) on bounded volumes.
- Precomputed TUI palette tables at comptime, reused persistent `NodeClient`
  connections across status polls, and added UTF-8 display-width truncation.
- Split test compilation from `zig build check`, added `pidfd` + `SIGKILL`
  escalation in `LabNode.stop`, normalized empty S3 environment variables,
  fixed `fail_next_get` scheduling in the 5,000-seed wipe drill (100% fault
  consumption across 32,034 faults), and refreshed recorded local and live R2
  benchmarks in [docs/book.md](docs/book.md) and
  [docs/benchmarks.json](docs/benchmarks.json).

## [1.0.0] - 2026-12-16

### Local storage and replication

- Added the Unix socket node, NBD export and interoperability tests, plus a
  read-only terminal UI and an interactive demo.
- Added ordered replication with `Local` and `LocalPlusOne` durability, bounded
  resync, a lab epoch authority and fenced online migration.
- Added content-addressed online backup to local directories and R2. Only one
  backup can run per volume. `Backup.verify` checks a recovery point on demand.
  Restored primaries require a fresh epoch before reusing a follower.
- Recovery reuses verified snapshot blocks and open segment handles. Bounded
  volumes track file growth and reclamation between directory scans.

### Remote durability and SQLite

- Added conditional head publication, group commit, crash takeover and
  lost-reply reconciliation. Remote format v3 embeds small batches in the
  head. Versions 1 and 2 require a fresh prefix.
- Added sparse Merkle verification, a bounded block cache and background
  cleanup. Compaction starts at 8 external deltas or 32 total by default.
  The S3 client limits GET bodies to 256 MiB unless configured otherwise.
- Added a SQLite VFS for exclusive WAL with FULL sync and rollback journals
  with EXTRA sync. It publishes the empty directory on first use, tracks
  free blocks and writes only changed metadata blocks.

### Operations and verification

- Added local and remote benchmarks, the SQLite wipe drill, conditional
  write and fencing probes, and [recorded results](docs/book.md#recorded-qualification-measurements).
  Seeded runs report scheduled and consumed faults separately.
- `mise run clean` removes only Zig output. `node:reset` validates the lab
  marker, takes the volume lock and rejects unknown entries before deletion.
- Added `-Dstrip=true` for executables and removed the empty static archive.

## [0.1.0] - 2026-12-14

First standalone local storage engine release on Linux `x86_64` with Zig `0.17.1`.

### Storage engine and durability

- Separate `Accepted`, `OS-written`, and `Durable` frontiers over fixed 4 KiB blocks and append-only segments (`seg-<hex>.mf`) with CRC32C record framing and BLAKE3 segment seal footers.
- Four-copy `manifest.mf` commit evidence with sequential per-slot syncs, repair-order safety, and `RecoveryRequired` admission latching on any `fsync` failure.
- Strict durable-frontier recovery: verify the selected checkpoint, snapshot catalog, contiguous tail, retained older block references, and physical root digest before repairing manifest copies, truncating uncommitted tails, or removing orphan files.
- Lab-directory safety guard (`PosixStorage.openLabDir`, `volume.mf` marker, exclusive `lock.mf`, and guarded unlink) refusing symlinks and device nodes.

### Copy-on-write maps, snapshots, compaction, and capacity

- Page-level copy-on-write `CowMap` (1,024 blocks per page) with reference-counted clones, page release on last discard, `compareAndRelocate`, and canonical encoding matching the flat `BlockMap`.
- Durable COW snapshots (`createSnapshot`, `readSnapshot`, `deleteSnapshot`, `snapshotIds`, `snapshotLogicalDigest`) supporting up to 16 active snapshots with flush/seal/rotate on partial segments and monotonic retired IDs.
- Resumable single-threaded compare-before-relocate compaction (`beginCompaction`, `stepCompaction`, `finishCompaction`, `abortCompaction`) where stale candidates drop without appending bytes or advancing sequences.
- Reader pins (`acquireReadPin`, `releaseReadPin`), dry-run `planGc`, and `collectGarbage` protecting live maps, snapshots, the selected checkpoint baseline, replay ranges, staged compaction sources, and active pins.
- Reserve-protected byte budgets (`capacityStatus`) with 80% low-space and 90% hard-refusal watermarks capped by a reserve of two maximum segments plus two maximum checkpoints.

### Verification

- Seeded deterministic simulation testing (`src/engine/dst.zig`) across 64 interleaved seeds and 16 bounded-capacity seeds against the in-memory `Reference` model, covering power loss, sector reordering, torn writes, lost replies, failed syncs, `ENOSPC`, compaction races, and post-ACK corruption.
- Real Linux process `SIGKILL` crash harness (`src/cmd/crash_lab.zig`) verifying 32 crash boundaries, kernel lock release, real-file corruption, and reserve-funded recovery.
- Architectural decision records `0001` through `0006` and operational guide in `docs/book.md`.
