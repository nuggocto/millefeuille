# Changelog

All notable changes to Millefeuille are documented here.

## [Unreleased]

### Local node, NBD, replication, backup, and TUI

- Serialized local Unix-socket node (`millefeuille-node`), NBD frontend with pure-Zig interop suite (`millefeuille-nbd-interop`), and interactive demo (`millefeuille-demo`).
- Lab write-epoch authority, ordered replication with bounded resync, and verified online migration with source fencing.
- Content-addressed online backup and verified restore targeting local object directories and Cloudflare R2 (`SigV4` HTTPS client and `cf` CLI wrapper).
- Read-only `libvaxis` terminal UI (`millefeuille-tui`) with auto-detected dark/light palettes, event-driven input, and latency sparklines.

### Remote-durable volume, SQLite VFS, and qualification benchmarks

- Object-store-backed `Remote` volume (`src/remote/`) with `If-None-Match: *` / `If-Match` single-writer head CAS, occupied-head refusal, crash takeover fencing, lost-reply reconciliation, and multi-writer group commit.
- Sparse Merkle `BlockTree` (format v2), bounded O(1) LRU block cache backed by an unlinked spill file, background compaction, and non-blocking background superseded-object deletion.
- `libsqlite3` VFS adapter (`src/sqlite/`) supporting exclusive `WAL + synchronous=FULL` and `DELETE + synchronous=EXTRA`.
- Reproducible qualification tools (`millefeuille-bench`, `millefeuille-wipe-drill`, `mise run bench`, `mise run wipe:drill`) covering local NVMe/`tmpfs`, live Cloudflare R2 conditional probes, split-brain zombie fencing (`--fence-s3`), `5,000`-seed deterministic fault injection (`--fault-seeds`), and ephemeral-container shootouts against Litestream `v0.5.20`.
- Architectural decision records `0007` through `0018`, consolidated [docs/book.md](docs/book.md), machine-readable [docs/benchmarks.json](docs/benchmarks.json), and project [README.md](README.md).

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

- Seeded deterministic simulation testing (`src/dst.zig`) across 64 interleaved seeds and 16 bounded-capacity seeds against the in-memory `Reference` model, covering power loss, sector reordering, torn writes, lost replies, failed syncs, `ENOSPC`, compaction races, and post-ACK corruption.
- Real Linux process `SIGKILL` crash harness (`src/crash_lab.zig`) verifying 32 crash boundaries, kernel lock release, real-file corruption, and reserve-funded recovery.
- Architectural decision records `0001` through `0006` and operational guide in `docs/book.md`.
