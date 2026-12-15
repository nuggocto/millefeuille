# 0013. Use the same backup contract for native S3 and the cf CLI

Both adapters implement `ObjectStore`. The [backup format](0012-online-backup-and-restore.md)
and verification rules stay the same. Each adapter validates the bucket,
relative prefix and flat object key before sending a request. The caller
serializes operations and owns configuration strings.

## Native S3

Use path-style requests with Zig's HTTP client. Require HTTPS outside
loopback and leave redirects to the caller. Sign the SHA-256 payload hash,
host including any explicit port, UTC date, optional session token and
conditional headers. Encode path bytes with uppercase hex escapes and
preserve slashes. The SigV4 scope uses service `s3` and defaults to region
`auto`. Backup content hashes remain BLAKE3.

An immutable put sends `If-None-Match: *`. HTTP 409 and 412 return
`ObjectAlreadyExists` for this condition. The lower-level API also
supports unconditional writes and `If-Match`. Pass the exact ETag from
a previous response, including quotes. A failed match returns
`PreconditionFailed`. A lost response requires another read to learn
whether a change took effect.

## CLI

Run `cf r2 objects` with an argument vector. Read GET output as binary
and use a private scratch file for PUT. Check exact keys in the JSON
prefix listing before a write. Use forced, noninteractive deletes.
The lookup and upload are separate commands. Give this adapter one
writer per prefix. Use the native API when writers need atomic
preconditions.

## Verification and cleanup

Automated tests use a loopback HTTP server, fixed signing vectors and a
temporary mock CLI. The opt-in executable uses a fresh random subprefix
of an existing bucket. It runs the same workload, including a deliberately
damaged second manifest. It records keys before PUT so cleanup covers
a stored object whose reply was lost. It excludes explicit conflicts.
On normal return or error, try each recorded delete even if one fails.
Report failures and the exact run prefix for manual recovery after an
interruption. No bucket creation or prefix-wide deletion is needed.
