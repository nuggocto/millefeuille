# millefeuille

A log-structured 4 KiB virtual block-storage engine written in Zig, paired with
a remote-durable SQLite VFS backed by S3/R2 conditional writes.

This is a learning-driven systems project built from scratch to test a concrete
question: can an ephemeral container with no persistent disk run real embedded
SQLite with zero lost acknowledged commits (`RPO = 0`), strict single-writer
fencing, and no external database server—using only an object store?

## What it includes

- **Local log-structured block engine (`src/core/`, `src/storage/`):** fixed
  4 KiB blocks, append-only segments (`CRC32C` framing + `BLAKE3` seals),
  four-copy `manifest.mf` commit evidence, copy-on-write page maps and
  snapshots, incremental compaction, garbage collection, NBD export, and a
  read-only `libvaxis` TUI.
- **Remote-durable volume & SQLite VFS (`src/remote/`, `src/sqlite/`):**
  sparse `BlockTree` with incremental Merkle hashing, bounded LRU block cache
  with unlinked spill file, background compaction, multi-writer group commit,
  `If-Match` / `If-None-Match: *` single-writer fencing, and a `libsqlite3` VFS
  adapter (`WAL + EXCLUSIVE + FULL` and `DELETE + EXTRA`).
- **Deterministic simulation & crash testing (`src/dst.zig`, `src/crash_lab.zig`):**
  seeded fault injection covering power loss, torn writes, lost PUT replies,
  stale-ETag races, and Linux `SIGKILL` process boundaries.

## Quick start

Requires Zig `0.17.1` on Linux `x86_64` and `libsqlite3-dev` (for the SQLite
VFS and wipe drill; the core engine has no C dependencies).

```sh
# Format, type-check, test (debug + safe), and build
mise run ci

# One-command local SQLite wiped-disk drill (no cloud credentials needed)
mise run wipe:drill

# Local storage engine and remote group-commit benchmarks
mise run bench

# Interactive TUI demo
mise run demo
```

## Measured highlights

Measured on Linux `x86_64` (Intel Core Ultra 9 288V, Zig `0.17.1`
`ReleaseSafe`, SQLite `3.55.0`) against local NVMe `btrfs` and live Cloudflare
R2 (`weur` bucket from a European residential link). Full tables and
methodology live in [docs/book.md](docs/book.md) and
[docs/benchmarks.json](docs/benchmarks.json).

| Workload | Result |
| --- | --- |
| Live R2 wiped-disk SQLite (`50` / `200` / `500` / `1,500` commits, `50` wipes) | `0` lost acknowledged rows, `PRAGMA integrity_check = ok` on every wipe |
| Live R2 `27.8 MiB` indexed DB inside `4 MiB` RAM cap (`20` wipes) | `7,119` live blocks held at `1,024` resident (`229,514` evictions, `0` lost) |
| Live R2 group-commit scaling (`1 → 128` concurrent writers) | `1.39 → 97.07` flushes/s (`69.7×`), `3.03 → 0.047` PUTs/flush (`$1.36 → $0.021` / 100k) |
| Live R2 sustained endurance (`10,000` flushes, `128` writers) | `86.08` flushes/s (`63.3×` batching, `0.0478` PUTs/flush, `1,024/1,024` verified) |
| Live R2 container shootout (`40` commits, `5` hard kills, same bucket) | Millefeuille `0` lost vs. Litestream `v0.5.20` (`1s` & `100ms`): `40` burst / `11` paced lost |
| Live R2 zombie-writer split-brain fencing (`5` rounds) | `5/5` stale-epoch writes rejected via R2 `If-Match` `412` (`error.Fenced`) |
| Local NVMe `btrfs` (`100,000` ops, `400 MiB` written) | `30.0k` seq write IOPS, `607.8k` rand read IOPS, `1.01×` write amp, `394× → 1.03×` space amp |
| Deterministic fault injection (`5,000` seeds, `32,034` faults) | `63,560` flushes, `29,522` takeovers, `0` corruptions, `0` lost acks |

## Honest tradeoffs

- **Single-writer latency:** Unbatched single-writer commits wait on object
  storage RTT (`~475–535 ms` p50 from a residential link; lower inside a cloud
  region, but never `< 1 ms` like local WAL or async Litestream). Concurrent
  writers amortize both latency and PUT cost via group commit.
- **Cold-start time:** After a full disk wipe, reopening downloads the
  compacted base and delta chain (`2.5 s` at `0.4 MiB`, `5.5 s` at `8 MiB`,
  `15.1 s` p50 at `27.8 MiB` over a residential link).
- **Compaction tail spikes:** Foreground cleanup after background base
  publication causes `p99` spikes (`3.2–10.4 s` on live R2 depending on DB
  size).

## Documentation

- [docs/book.md](docs/book.md) — architecture, operations, CLI usage, and full benchmark tables
- [docs/benchmarks.json](docs/benchmarks.json) — machine-readable benchmark dataset
- [docs/decisions/](docs/decisions/) — architectural decision records (`0001`–`0018`)
- [PROJECT.md](PROJECT.md) — specification and durability invariants
