# Millefeuille

[Project site](https://mille-feuille.org)

Millefeuille is a log-structured block storage engine written in Zig.
Its SQLite VFS tests a practical question. Can a container lose its
entire disk and recover every acknowledged SQLite commit using only an
object store?

## What it includes

- The [local engine](src/engine/) stores 4 KiB blocks in append-only
  segments with CRC32C records and BLAKE3 seals. Four manifest copies
  protect the durable frontier. Copy-on-write snapshots share map pages
  while compaction and garbage collection reclaim unused space.
- The [node](src/node/) exports a Unix socket protocol and NBD.
  A [read-only terminal UI](src/tui/) shows volume state.
- [Replication](src/replication/) supports local and replicated flushes
  and fenced migration. [Backups](src/backup/) reuse content-addressed
  objects and restore verified images into a fresh lab.
- The [remote volume](src/remote/) publishes small commits in one
  conditional PUT. It supports group commit, single-writer fencing, a
  sparse Merkle tree, a bounded block cache and background compaction.
  The [SQLite VFS](src/sqlite/) supports exclusive WAL with FULL sync
  and DELETE with EXTRA sync.
- The [seeded simulator](src/engine/dst.zig) exercises power loss and
  torn writes. The [Linux crash lab](src/cmd/crash_lab.zig) kills
  processes at write, sync and publication boundaries.

## Quick start

Requires Zig `0.17.1` on Linux `x86_64` and `libsqlite3-dev` (for the SQLite
VFS and wipe drill). The core engine has zero C dependencies.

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
methodology appear in [docs/book.md](docs/book.md) and
[docs/benchmarks.json](docs/benchmarks.json).

| Workload | Result |
| --- | --- |
| Live R2 wiped-disk SQLite (`50` / `200` / `500` / `1,500` commits, `50` wipes) | `0` lost acknowledged rows, `PRAGMA integrity_check = ok` on every wipe |
| Live R2 `8.0 MiB` indexed DB (`500` commits, `15` wipes, `4 MiB` cache) | `p50 386.2 ms`, `p99 888.8 ms`, `2.21 TPS`, `1.55 s` cold p50, `703/255/172` PUT/GET/DEL, `0` lost |
| Live R2 `27.8 MiB` indexed DB with a `4 MiB` block cache (`20` wipes, v1.0.0) | `7,119` live blocks held at `1,024` resident (`225,635` evictions, `393.7 ms` p50, `3.80 s` cold p50, `0` lost) |
| Live R2 group-commit scaling (`1 → 128` concurrent writers) | `2.87 → 115.07` flushes/s (`64×` batching), `1.020 → 0.023` PUTs/flush (`$0.46 → $0.011` / 100k) |
| Live R2 sustained endurance (`10,000` flushes, `128` writers, v1.0.0) | `186.77` flushes/s (`p99 1.03 s`, `63.3×` batching, `0.030` PUTs/flush, `$0.013` / 100k, `1,024/1,024` verified) |
| Live R2 container shootout (`40` commits, `5` hard kills, same bucket, v1.0.0) | Millefeuille `0` lost (`226.2 ms` p50, `0.86 s` cold) vs. Litestream `v0.5.20` (`1s` & `100ms`): `40` burst / `11` paced lost |
| Live R2 zombie-writer split-brain fencing (`5` rounds) | `5/5` stale-epoch writes rejected via R2 `If-Match` `412` (`error.Fenced`, `22.6 s`) |
| Local NVMe `btrfs` (`100,000` ops, `~391 MiB` written) | `41.6k` seq write IOPS, `519.4k` rand read IOPS, `1.01×` write amp, `394× → 1.03×` space amp, `17.1 ms` clean recovery |
| Seeded drill (`5,000` seeds, `32,034` faults scheduled) | `32,034/32,034` exercised (`100%`, incl. `7,961` GET timeouts), `63,882` flushes, `29,200` takeovers, `8.69 s`, `0` corruptions or lost acks |

## Tradeoffs

- A small commit waits for one conditional PUT. On the residential link,
  median WAL commit latency ranged from 361 to 395 ms across the refreshed
  tiers (167–338 ms for raw single-writer flushes depending on WAN RTT).
  Group commit lets concurrent callers share that PUT.
- Format v3 sends up to 256 KiB of retained inline deltas on every head
  update. Set `max_inline_head_bytes = 0` to store all deltas externally.
  By default, background compaction starts at 8 external deltas, 32 total
  deltas, or once two or more inline deltas fill 75% of the inline budget.
- A cold start fetches the head, any base and external deltas in 8-way
  concurrent waves. Median recovery took 0.83 s at 0.4 MiB, 1.19 s at
  4.8 MiB, 1.55 s at 8.0 MiB and 3.80 s at 27.8 MiB (v1.0.0). Network
  conditions varied between measurement sessions.
- Background deletion keeps cleanup off the commit path. After a crash or
  `abandon()`, unreachable objects can remain until an external prefix
  cleanup removes them. `RemoteStore` cannot list objects.

## Documentation

- [docs/book.md](docs/book.md) — architecture, operations, CLI usage, and full benchmark tables
- [docs/benchmarks.json](docs/benchmarks.json) — machine-readable benchmark dataset
- [docs/decisions/](docs/decisions/) — architectural decision records (`0001`–`0020`)
