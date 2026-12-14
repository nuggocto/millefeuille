# Millefeuille Book

Operational and architectural reference for the Millefeuille storage engine.
Updated whenever behavior, layout, setup, or operation changes.

## Status

The Zig package provides a synchronous local block volume with append,
discard, durable flush, FUA, checkpoints and crash recovery. The same
engine runs on Linux files or the seeded simulator. The specification
lives in `PROJECT.md` and repository rules live in `AGENTS.md`.

## Toolchain and checks

- **Compiler:** Zig `0.17.1` on Linux `x86_64`
- **Format check:** `zig fmt --check .`
- **Type check:** `zig build check`
- **Tests:** `zig build test` and `zig build test -Doptimize=safe`
- **Build:** `zig build` and `zig build -Doptimize=safe`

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
Opening verifies that checkpoint, replays the committed tail, checks
the map root and reads older live blocks before modifying any files.
Only then can recovery repair manifest copies, truncate uncommitted bytes
and remove newer orphan files. Corruption of the selected state fails
the open with `Corrupt`.

`replayFullLog(allocator)` returns a caller-owned map of the committed
history starting at segment one. Call `deinit` on that map. Compare it
with the recovered map immediately after opening. `logicalDigest()` hashes
the current visible bytes, including any unflushed writes.

## Reference model and storage backends

`Reference.init` takes an allocator and a block count. The model stores two
full images in memory. Reads see writes immediately. A flush copies the
visible image to the durable image. A crash restores the durable image.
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

The simulation runs seeds 0 through 63. Each seed controls the order of
operations, block contents, fault timing and which dirty sectors survive.
On failure the driver prints the seed and I/O step. Replay a seed on the
same revision with `zig run src/dst.zig -- 17`. The command prints the step
count, durable sequence and logical digest.

After each simulated restart, the driver checks every block and the logical
digest against the reference model, then compares the recovered map and
manifest root with full replay. An interrupted commit may recover either
complete frontier. When only the reply was lost, recovery must include the
new write. The suite also injects failed syncs, exhausted space and damage
to acknowledged data. A separate test uses the default 64 MiB volume.

The Linux runner uses private directories under `/tmp`. It kills children
after writes, segment sync, each manifest slot write and sync, and before
the flush reply. The parent checks the signal with `waitpid`, reopens the
volume and verifies another write survives a flush and reopen. It also
checks lock release, an injected sync error and corruption of real files.
`SIGKILL` leaves the kernel page cache intact. The simulator covers power
loss, torn writes and sector reordering.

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
