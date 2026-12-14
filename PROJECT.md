---
tags: [zig, learning, project, millefeuille, storage, snapshots, replication, recovery, sqlite, object-storage, cloudflare, containers]
created: 2026-09-04
updated: 2026-12-14
status: planning
license: Apache-2.0
domain_candidate: mille-feuille.org
domain_status: not registered in the .org registry on 2026-11-17; price not checked; not registered by this project
---

# Millefeuille

A log-structured virtual block-storage engine in Zig. Learn the difference
between visible and durable writes, then add snapshots, compaction, capacity
protection, a local protocol (NBD), replication, backup/restore, and remote
durability.

The project also has a concrete real-world target beyond learning: keep a
SQLite database intact on a machine whose disk is wiped at every restart (such
as Cloudflare's container service today). Phases 1–2 form the standalone local
engine (`0.1.0`), and the later tracks stay in this plan as independent
post-`0.1.0` continuations.

No implementation exists yet. Start on local Linux with one Zig package, a
sparse 64 MiB volume, fixed 4 KiB blocks, and synchronous tests.

**Release:** `0.1.0` is the standalone local engine (Phases 1–2; `0.0.1` is
append, flush, and recovery). Later tracks (NBD, replication, backup/restore,
the R2 wiped-disk target, and the presentation site) do not block `0.1.0`.

**Type:** learning.

## First experiment: what survived the crash?

Write pattern A to block 7 as sequence 1. A normal write makes A visible to
reads, without promising power-loss durability. Flush through sequence 1, then
overwrite block 7 with B as sequence 2 without another flush. Kill the process
and test recovery under your fault model.

| Frontier | Meaning |
| --- | --- |
| Accepted | The engine admitted the operation and fixed its order |
| OS-written | File I/O returned; bytes may still sit in volatile OS/disk caches |
| Durable | Data and metadata are synced (`fsync`), with protected commit evidence |

After flush acknowledges, recovery uses **strict durable-frontier recovery**:
it restores state through the last committed frontier (sequence 1), discards
uncommitted tail bytes past all committed extents (so un-flushed sequence 2 does
not survive a crash), or reports `Corrupt`—never silently dropping committed
data or rolling back to an older root. Test both real process kills and seeded
deterministic simulation of lost, reordered, and torn writes (killing a process
alone leaves the kernel page cache alive), plus lost flush replies where the
caller gets an unknown outcome.

## The target: a database on a disk that gets wiped

### The problem and existing approaches

Cloudflare's container service has ephemeral disks: a restarted container
starts from a fresh disk (recheck their FAQ before publishing).

- **Litestream** copies SQLite changes to S3-compatible storage asynchronously
  (every second by default). If the container dies between acknowledging a write
  and the next upload, that write is gone.
- **Cloudflare's FUSE suggestion** mounts object storage as a folder, with a
  warning that it will not behave like a local disk.

The gap is a flush that returns only after data is safe outside the container,
without forcing every single write to pay its own full round trip when writes
can batch.

### How Millefeuille fits

The engine already separates accepted, OS-written, and durable writes. The
wiped-disk track adds a **`Remote`** durability level:

- **`Remote` durability:** Flush acknowledges only after immutable delta
  segments and a commit record are uploaded to R2, and a conditional `If-Match`
  update publishes that record through one authoritative head object per volume.
  On a wiped disk, the local file is only a cache.
- **Group commit:** While one upload is in flight, later writes and flushes
  batch into the next upload so callers share segment uploads and head
  publication.
- **Single writer via conditional head (`If-Match`):** Create a new head with
  `If-None-Match: *`. Acquire a vacant head or publish a new commit by replacing
  the observed head with `If-Match` on its opaque ETag, incrementing epoch on
  takeover. A normal second opener refuses an occupied head.
- **Uncertain replies:** On timeout, `412`, or `409`, stop admitting new writes
  and read back the head and commit record to check whether your operation ID
  landed or another writer took over. Never blindly refresh the ETag and replay
  stale work. Clean shutdown marks the head vacant; crash takeover is an
  explicit supervisor action after confirming the old container stopped.
- **Start from nothing:** A fresh container reads the authoritative head,
  verifies its commit record, and fetches the referenced delta segments (with
  periodic compaction so cold-start request counts stay bounded). Cold-start
  time vs. volume size is a key number to publish.

### Reaching SQLite

| Route | Needs | Notes |
| --- | --- | --- |
| SQLite VFS plugin calling Millefeuille directly | Native code loaded into SQLite (C/Zig or cgo) | **Primary choice:** no `/dev/fuse` privileges, maps `xWrite`/`xSync`/`xDelete` onto remote-durable blocks via a small virtual-file layer (handling unaligned journal/WAL frames, sizes, and truncation for db + journal/WAL) without building a POSIX filesystem |
| Minimal FUSE filesystem with `direct_io` | `/dev/fuse`, mount permissions, crash-safe POSIX semantics | Secondary/optional route (separate phase if ever chosen) |
| Kernel NBD client over Phase 3 NBD / `ublk` | Root + kernel modules | Likely unavailable in managed containers; verify before relying on it |

Before building the full Phase 6 track, run a small local probe with one SQLite
connection, `journal_mode=DELETE`, and `synchronous=EXTRA`. Keep both the
database and its rollback journal (plus directory/size metadata) on the remote-
durable store; preserve journal-before-database ordering and durable journal
deletion across crashes.

Expect `DELETE` + `synchronous=EXTRA` to be slow because SQLite syncs journal,
database, and directory sequentially (3 remote round trips per commit; group
commit cannot merge sequential syncs on one connection). Calculate expected TPS
from measured R2 latency first. `WAL` with `locking_mode=EXCLUSIVE` and
`synchronous=FULL` (one sync per commit, no shared-memory file) is the natural
second configuration to try after that.

Note: "Durable" here means "acknowledged by R2", and testing uses synthetic data
on your own account—no affiliation with Cloudflare.

## Open design: commit evidence

Resolve this first in Phase 1 and record the decision in
`docs/decisions/0001-commit-evidence.md`. Recovery needs commit evidence naming
the committed frontier, extents, and root digest that remains interpretable
even if the log tail is corrupt.

Distinguish two failure cases when evaluating designs:

- **Interrupted unacknowledged commit:** power drops while writing the new
  commit copy before flush acknowledges. Recovery must recover cleanly to the
  previous committed frontier rather than bricking the volume.
- **Corrupted acknowledged commit:** corruption hits a manifest copy or a
  committed extent *after* flush acknowledged. Recovery must still reach the
  committed frontier or fail closed as `Corrupt`, never silently rolling back to
  an older root.

Two alternating slots alone cannot tell those two cases apart because a torn
unacknowledged write and post-ACK corruption of the newer slot look identical on
disk. Candidate designs therefore need 3+ redundant copies (such as a 3- or
4-copy quorum superblock written sequentially with syncs) or a separate
redundant commit witness. Prototype the smallest version, interrupt and corrupt
every step (last acknowledged record, each manifest copy, directory entry, and
referenced extent), and pick the design that handles both cases cleanly.

## Technical stack and shape

| Area | Planned choice |
| --- | --- |
| Language & build | Zig `0.17.1`, single package (`build.zig`, `build.zig.zon`), Linux `x86_64` |
| Engine core | Synchronous pure state/ordering core with a 4 KiB block-addressed API over a narrow positional-file and directory-sync storage interface (`pread`/`pwrite`/`fsync`/`ftruncate`/`flock`/dir `fsync`), backed by Linux syscalls in production and a seeded fault-injecting simulator for DST |
| Durable format | Versioned little-endian records, checkpoints, and manifests: CRC32C for record/header/block framing; BLAKE3 for checkpoint/snapshot roots, logical-state digests, and content-addressed backup/R2 objects |
| Maps | Flat reference map first, then chunked copy-on-write (COW) pages and immutable snapshot roots |
| Phase 3 node | Binary Unix-domain socket protocol + NBD server front end over owned I/O workers |
| Backups & Phase 6 R2 | Local content-addressed object directory first; S3-compatible R2 client over `std.http.Client` + `std.crypto` SigV4 |
| Phase 6 SQLite front end | SQLite VFS plugin (primary); optional FUSE with `direct_io` only if needed |
| Optional display | Read-only local Zig TUI (`libvaxis`, MIT) |
| Presentation | Post-`0.1.0` static Astro site on Cloudflare Pages (`millefeuille-site`) |

```text
workload -> node A -> local segments + COW map/checkpoint roots
              |
         ordered replication -> node B
              |
       sealed backup / R2 remote head -> object store

bounded observations -> optional TUI (never in the I/O path)
```

## Durability and storage invariants

These are the real core of Millefeuille—keep them strict:

- **Visible vs. durable:** Normal writes are visible after OS write; flush and
  `FUA` acknowledge only after file `fsync`, parent directory `fsync` (for newly
  created segments, checkpoints, or renamed manifests), and published commit
  evidence. `FUA` provides prefix durability: it persists all accepted writes up
  through its sequence so the durable frontier stays monotonic.
- **Fail closed on corruption & strict frontier recovery:** Recovery restores
  the last committed frontier and truncates only bytes proven to be past every
  committed extent (discarding uncommitted tail writes). A corrupt acknowledged
  commit or referenced extent is `Corrupt`, never a reason to silently roll back
  to an older manifest.
- **Failed sync:** Entering a failed `fsync` closes admission (`RecoveryRequired`)
  because retrying `fsync` does not guarantee earlier dirty pages reached disk;
  recover via verified rewrite or backup restore.
- **Explicit zeroes:** Only never-written or durably discarded blocks read as
  zero. Bad checksums or missing references return errors.
- **COW snapshots:** Shared map pages copy on first post-snapshot write. Taking
  a snapshot/backup baseline flushes, seals/syncs the active segment (even if
  partially full), rotates to a fresh segment ID, and publishes durably.
- **Safe compaction:** Copy live blocks from sealed segments under reserved
  space; relocate a map entry only if it still points to the old location and
  sequence (compare-before-relocate so newer writes win). In `0.1.0`, run
  compaction as resumable single-threaded steps interleaved with writes and
  snapshot deletions so races are exercised deterministically under DST before
  multi-worker I/O is added. Delete old segments only when no live root,
  snapshot, reader, or backup job references them.
- **Capacity protection:** Account allocated segment/metadata/temp bytes once
  (snapshot-pinned garbage is not free). Refuse new writes before recovery,
  sealing, or compaction reserves are exhausted.
- **Replication & fencing (Phase 4):** `Local` requires source durability;
  `LocalPlusOne` requires source and follower without silently downgrading. A
  simple single-process lab authority assigns write epochs; migration fences the
  old source before promoting the target. Keep logical-state digests separate
  from physical checkpoint digests.
- **Uncertain timeouts & safety:** A caller timeout stops waiting without
  canceling an in-flight write/sync (`OutcomeUnknown`); retain buffers until
  completion and join workers on shutdown. Operate only inside marked lab
  directories with synthetic data: refuse block/char devices (`S_ISBLK`/
  `S_ISCHR`), require explicit volume `init`, and require a volume marker/header
  file before opening or deleting anything inside the directory.

## Typical working scale

| Resource | Working size / defaults |
| --- | --- |
| Default volume / initial specimen / block | 1 GiB / 64 MiB / 4 KiB |
| Segment / COW page / max snapshots | 4 MiB (1 MiB for 64 MiB specimen) / 1,024 blocks / 16 |
| Watermarks | 80% low-space, 90% hard refusal (always reserve >= 2 segments + 2 checkpoints) |
| Remote uploads in flight / unacked buffer (Phase 6) | 2 / 16 MiB |

Small segments are intentional so compaction and reserves get real exercise on a
64 MiB–1 GiB lab volume.

## Build roadmap

### Phase 1 — Append, FUA/flush, recovery, `0.0.1`

- [x] Set up the Zig `0.17.1` package (Apache-2.0 `LICENSE` is already in
      place), CI, a small in-memory logical reference model, the narrow storage
      interface + seeded DST fault simulator, and resolve the
      [commit-evidence design](#open-design-commit-evidence).
- [x] Implement typed IDs, exclusive volume lock, lab-directory safety guard,
      checksummed records, flat block map, discard/zero reads, segment sealing,
      and ordered frontiers.
- [x] Add FUA/flush (with parent directory `fsync`), protected commit evidence,
      checkpoint/root publication, and strict durable-frontier recovery
      (verifying bounded-tail recovery matches full replay).
- [x] Run seeded DST fault injection (torn writes, write reordering, lost
      volatile page cache, `ENOSPC`, failed `fsync`, dropped flush replies) and
      crash-test real processes at write/sync/root/reply boundaries, corrupting
      acknowledged records.

**Done when:** recovery preserves every acknowledged durable write, fails closed
on corruption, and reproduces create/write/flush/kill/reopen cleanly.

### Phase 2 — COW snapshots, discard, compaction, and capacity, `0.0.2` -> `0.1.0`

- [x] Implement page-level COW maps against the flat reference and measure
      actual memory and clone cost.
- [x] Add flush/seal/rotate snapshots (including crash tests before a segment
      fills) and snapshot deletion by root removal.
- [x] Implement compare-before-relocate compaction, pinned-snapshot/reader
      safety, dry-run GC, crash-safe compaction recovery, and reserve-protected
      capacity enforcement.
- [x] Test interleaved writes and snapshot deletions during incremental
      compaction and verify low-space refusal preserves recovery and reclaims
      space after deletion.

**Done when:** all live and snapshot reads match the reference, stale
compaction relocations cannot overwrite newer writes, and the standalone local
engine ships cleanly as `0.1.0`.

---

## Post-`0.1.0` extensions

Continue only after Phase 2 (`0.1.0`) passes. Each track below stands on its own.

### Phase 3 (post-`0.1.0`) — Local node protocol and NBD

- [x] Add a versioned binary Unix-domain socket protocol
      (`read`/`write`/`FUA`/`flush`/`discard`/`snapshot`/`status`/`shutdown`)
      over bounded I/O workers.
- [x] Run sequential, random, overwrite, flush, and snapshot workloads over real
      sockets, testing slow/blocked I/O and clean shutdown.
- [x] Add an NBD server front end on a Unix-domain socket (fixed-newstyle,
      simple replies, `read`/`write`/`flush`/`trim`/FUA/`disconnect`), driving
      it without root via `fio`'s NBD engine and `libnbd`.
- [ ] Optional, in a throwaway VM only: attach via kernel NBD, format a
      filesystem, and run a file workload.

**Done when:** both protocols match the logical reference across restarts and
shutdown drains all in-flight work cleanly.

### Phase 4 (post-`0.1.0`) — Replication, fencing, and optional online migration

- [ ] Implement `Local` and `LocalPlusOne` durability with ordered log shipping,
      separate receive/durable ACKs, gap repair, and finite resync (no silent
      downgrade when a follower dies).
- [ ] Persist write epochs from a simple lab authority and reject stale-epoch
      writes across restarts.
- [ ] Optional: online migration (copy sealed snapshot, catch up delta, verify
      logical digest at cutover, fence old source, promote target).

**Done when:** durable frontiers agree, only one writer owns a volume, and
fenced sources cannot publish stale writes.

### Phase 5 (post-`0.1.0`) — Online backup/restore and optional R2 / TUI

- [ ] Implement content-addressed backup to a local object directory (pinned
      sealed baseline, manifest-last commit) and verified restore into a fresh
      directory. Test backing up before the first segment fills while writes
      continue.
- [ ] Optional: run the same backup/restore contract against an R2 test prefix.
- [ ] Optional: add a small read-only `libvaxis` TUI showing volume state,
      frontiers, and compaction status.

**Done when:** restored live and snapshot data matches the baseline exactly and
partial backups can never be restored.

### Phase 6 (independent post-`0.1.0` track) — Remote-durable flush and wiped-disk drill

Depends only on the Phase 2 local engine + R2 client (not Phases 3 or 4).

- [ ] **Entry spike:** Verify Zig's `std.http.Client` + TLS + SigV4 against R2
      (`PutObject` with `If-None-Match: *` and `If-Match`, `GetObject`,
      timeouts, `412`/`409` handling) and run the local single-connection SQLite
      VFS probe (`DELETE` + `synchronous=EXTRA`) before building the full track.
- [ ] Record what a Cloudflare container currently permits (R2 access, memory,
      ephemeral disk size).
- [ ] Implement `Remote` durability with group commit, variable-size immutable
      delta segments + periodic compaction, and the `If-Match` authoritative
      head protocol. Test against a local precondition-checking mock store (with
      dropped replies and stale-ETag races), then against R2.
- [ ] Verify occupied-head refusal for a second opener and explicit crash
      takeover after container termination.
- [ ] Finish the SQLite VFS adapter covering database, journal, sizes, and
      directory sync.
- [ ] Run the wipe drill locally (randomly deleting the local directory,
      restarting from nothing, checking SQLite integrity and every acknowledged
      row), then repeat inside a real container.
- [ ] Run the same wipe schedule against default Litestream (clearly noting it
      is asynchronous by design) and compare lost acknowledged rows.
- [ ] Measure commit latency, throughput, cold-start time vs. volume size, and
      R2 request counts.

**Done when:** zero acknowledged rows are lost across the wipe schedule, SQLite
recovery passes, stale epochs are fenced out, and latency/cost numbers are
published.

### Phase 7 (post-`0.1.0`) — Full qualification and site, `0.2.0`

- [ ] Freeze formats and artifacts; benchmark IOPS, latency, write/space
      amplification, snapshot cost, and recovery time.
- [ ] Add a one-command local wipe drill (using the local mock store so anyone
      can reproduce it without cloud credentials).
- [ ] Publish the [presentation site](#presentation-site) with the recorded wipe
      drill, numbers, write-up, and GitHub link.

## Further technical ideas

Later, if measurements justify it: kernel NBD/`ublk`, `io_uring`, or aligned
`O_DIRECT` (always on throwaway virtual devices, never real data disks).

## Presentation site

Companion post-`0.1.0` static Astro site on Cloudflare Pages in its own
`millefeuille-site` repository (planned for `mille-feuille.org`, or a Pages
preview URL until registered). No backend, accounts, or tracking.

- **Overview & wipe-drill replay:** An interactive replay of a real recorded
  wipe drill (not live in-browser) showing rows acknowledged, disk wipe, restart
  from nothing, what R2 vs. local disk held at each step, and a side-by-side
  comparison with default Litestream—plus a small replay of the Phase 1
  write/flush/crash experiment.
- **What was built and learned:** Short write-ups on commit evidence, crash
  recovery, COW snapshots, compaction races, capacity limits, replication, and
  running SQLite on a wiped disk (with latency, restart time, and R2 request
  costs).
- **Links & changelog:** GitHub repo, install/local wipe-drill command, release
  changelog, and Mille artwork.

## Name, art brief, and domain notes

Millefeuille is the French pastry meaning "a thousand layers": stacked segments,
retained snapshots, nothing pulled out from the middle. Use `millefeuille` for
the package and commands (later `millefeuille-node`, `millefeuille-lab`,
`millefeuille-tui` if split).

Artwork follows a working engine. **Mille** is a round alpine marmot with tawny
fur, cream belly, white pastry toque, and moss-green apron, stacking numbered
pastry trays and checking a notebook before shelving them (keeping older labeled
trays intact). Face under the toque and three stacked layers form the icon.

Domain candidate: `mille-feuille.org` (unregistered on 2026-11-17;
`millefeuille.org` is taken). Recheck availability before registering; use a
Pages preview address until then.

## References

- [Linux `fsync`](https://man7.org/linux/man-pages/man2/fsync.2.html)
- [NBD protocol](https://github.com/NetworkBlockDevice/nbd/blob/master/doc/proto.md) and [libnbd](https://libguestfs.org/libnbd.3.html)
- [Linux `ublk`](https://docs.kernel.org/block/ublk.html) and [`io_uring`](https://docs.kernel.org/io_uring/)
- [R2 S3 API](https://developers.cloudflare.com/r2/api/s3/api/) and [conditional operations](https://developers.cloudflare.com/r2/api/s3/conditional-operations/)
- [SQLite atomic commit](https://www.sqlite.org/atomiccommit.html) and [`PRAGMA synchronous`](https://www.sqlite.org/pragma.html#pragma_synchronous)
- [Cloudflare Containers FAQ](https://developers.cloudflare.com/containers/faq/)
- [Litestream](https://litestream.io/how-it-works/) and [tips](https://litestream.io/tips/)
- [Linux FUSE](https://docs.kernel.org/filesystems/fuse/index.html)
- [Zig documentation](https://ziglang.org/documentation/)
- [Astro static output](https://docs.astro.build/en/reference/configuration-reference/#output) and [Cloudflare Pages](https://developers.cloudflare.com/pages/configuration/build-configuration/)
