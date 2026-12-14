# Millefeuille Book

Operational and architectural reference for the Millefeuille storage engine.
Updated whenever behavior, layout, setup, or operation changes.

## Status

Pre-implementation. The specification lives in `PROJECT.md` and repository
rules live in `AGENTS.md`. Architectural decisions are recorded under
`docs/decisions/`.

## Toolchain and checks

- **Compiler:** Zig `0.17.1` on Linux `x86_64`
- **Format check:** `zig fmt --check .`
- **Type check:** `zig build check`
- **Tests:** `zig build test` and `zig build test -Doptimize=safe`
- **Build:** `zig build` and `zig build -Doptimize=safe`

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

None yet. First planned record: `docs/decisions/0001-commit-evidence.md`.
