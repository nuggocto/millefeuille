# 0020. Fence a restored primary until its write epoch advances

A backup stores logical images. Restoring two overwrites of one block
can produce a single log entry. A follower that already acknowledged
sequence 2 could then acknowledge a new write at sequence 2 without
ever receiving its bytes.

Preserve the backup's write epoch. For a nonzero epoch, mark the staged
manifest before publishing the restored volume. The marker must survive
reopen, checkpoint and local writes. Every manifest slot carries its own
CRC32C and uses the existing [quorum rule](0001-commit-evidence.md).

A marked slot uses local manifest version 3 with byte 124 set to 1.
Bytes 125 through 4091 must be zero. All earlier fields match
[version 2](0009-write-epochs-and-authority.md). Ordinary slots retain
version 2. Older readers reject a marked volume. The local manifest and
the remote head have independent version numbers.

`Primary.init` rejects the saved epoch with `StaleEpoch`. Obtain a fresh
lease from the authority, even when the owner stays the same. Adopting
the higher epoch clears the mark in the same manifest publication.
A populated follower invalidates its old progress on epoch change and
requires a new baseline. A restart with the original physical log can
still resume replication in the current epoch.

An unfenced backup has epoch zero. A primary already requires a positive
epoch. For backups restored by older engines, obtain a new lease before
replication because those restores carry no mark.
