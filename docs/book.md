# Millefeuille Book

Operational and architectural reference for the Millefeuille storage engine.
Updated whenever behavior, layout, setup, or operation changes.

## Status

The Zig package includes a logical reference model, Linux and simulated
storage, and a four-copy manifest. Segment storage, checkpoint verification,
and the volume API are still planned. The specification lives in `PROJECT.md`
and repository rules live in `AGENTS.md`.

## Toolchain and checks

- **Compiler:** Zig `0.17.1` on Linux `x86_64`
- **Format check:** `zig fmt --check .`
- **Type check:** `zig build check`
- **Tests:** `zig build test` and `zig build test -Doptimize=safe`
- **Build:** `zig build` and `zig build -Doptimize=safe`

## Using the package

`Reference.init` takes an allocator and a block count. The model stores two
full images in memory. Reads see writes immediately. A flush copies the
visible image to the durable image. A crash restores the durable image.
`logicalDigest` hashes visible blocks in ascending address order with BLAKE3.

`PosixStorage` borrows an open, syncable directory. Use a temporary lab
directory with synthetic data. `Storage` accepts single file names and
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
