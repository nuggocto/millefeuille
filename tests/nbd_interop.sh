#!/usr/bin/env bash
set -euo pipefail

node=${1:-./zig-out/bin/millefeuille-node}

fail() {
    printf 'nbd-interop: %s\n' "$*" >&2
    exit 1
}

[[ -f $node && -x $node ]] || fail "missing executable: $node"
for tool in nbdinfo nbdcopy fio python3 sha256sum truncate; do
    command -v "$tool" >/dev/null || fail "missing tool: $tool"
done
engines=$(fio --enghelp) || fail "fio --enghelp failed"
[[ $engines =~ (^|[[:space:]])nbd([[:space:]]|$) ]] || fail "fio was built without the NBD engine"

work=$(mktemp -d /tmp/millefeuille-interop-XXXXXXXX)
pid=
binary=$work/node.sock
socket=$work/nbd.sock
uri="nbd+unix:///?socket=$socket"

stop_node() {
    local child=$pid status=0
    kill -TERM "$child" 2>/dev/null || status=1
    wait "$child" || status=$?
    pid=
    if ((status != 0)); then
        printf 'node did not stop cleanly (status %d)\n' "$status" >&2
        return 1
    fi
    if [[ -e $binary || -e $socket ]]; then
        printf 'node left a socket behind\n' >&2
        return 1
    fi
}

cleanup() {
    local status=$?
    trap - EXIT INT TERM
    if [[ -n $pid ]]; then
        stop_node || status=1
    fi
    rm -rf -- "$work"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir "$work/lab"
mkfifo "$work/ready"

start_node() {
    local ready
    exec 3<>"$work/ready"
    "$node" --dir "$work/lab" --socket "$binary" --nbd-socket "$socket" --ready-fd 3 "$@" &
    pid=$!
    IFS= read -r -t 10 -N 1 -u 3 ready || fail "node readiness timed out"
    exec 3>&-
    [[ $ready == R && -S $binary && -S $socket ]] || fail "node listeners not ready"
}

restart_node() {
    stop_node
    start_node
}

start_node --init --blocks 1024 --segment-bytes 1048576 --capacity-bytes 33554432
nbdinfo --json "$uri" >"$work/info.json"
python3 - "$work/info.json" "$work/input" <<'PY'
import json
import pathlib
import sys

export, = json.loads(pathlib.Path(sys.argv[1]).read_text())["exports"]
expected = {
    "export-name": "",
    "export-size": 4194304,
    "can_flush": True,
    "can_fua": True,
    "can_trim": True,
    "block_size_minimum": 4096,
    "block_size_preferred": 4096,
    "block_size_maximum": 262144,
}
for key, value in expected.items():
    if export.get(key) != value:
        raise SystemExit(f"{key}: expected {value!r}, got {export.get(key)!r}")
pattern = bytes(range(1, 256))
size = 1024 * 1024
pathlib.Path(sys.argv[2]).write_bytes((pattern * (size // len(pattern) + 1))[:size])
PY
if nbdinfo --size "nbd+unix:///missing?socket=$socket" >/dev/null 2>&1; then
    fail "unexpected export accepted"
fi
echo "nbdinfo: export and capabilities verified"

copy_out() {
    nbdcopy --request-size=262144 "$uri" "$1"
}

compare_images() {
    local expected actual
    expected=$(sha256sum "$1")
    actual=$(sha256sum "$2")
    [[ ${expected%% *} == "${actual%% *}" ]] || fail "image mismatch: $1 and $2"
    printf 'restart SHA-256: %s\n' "${actual%% *}"
}

nbdcopy --request-size=262144 --flush "$work/input" "$uri"
restart_node
copy_out "$work/roundtrip"
truncate -s 4194304 "$work/input"
compare_images "$work/input" "$work/roundtrip"

run_fio() {
    local name=$1
    shift
    fio --name="$name" --ioengine=nbd --uri="$uri" --bs=4k --blockalign=4k \
        --verify_state_save=0 --eta=never --output-format=json --output="$work/fio.log" "$@" || {
        cat "$work/fio.log" >&2
        fail "fio $name failed"
    }
    python3 - "$work/fio.log" <<'PYTHON'
import json
import sys

with open(sys.argv[1]) as log:
    job, = json.load(log)["jobs"]
name = job["jobname"]
expected = 512 * 1024 if name in ("trimwrite", "randtrim") else 2 * 1024 * 1024
operation = "trim" if name == "randtrim" else "read"
if job["error"] or job[operation]["io_bytes"] != expected:
    raise SystemExit(f"{name}: expected {expected} {operation} bytes")
PYTHON
    printf 'fio: %s passed\n' "$name"
}

verify=(--verify=crc32c --do_verify=1 --verify_fatal=1)
run_fio sequential --rw=write --size=2M --fsync=32 --end_fsync=1 "${verify[@]}" --randseed=101
random=(--rw=randwrite --size=2M --io_size=2M --sync=1 --randseed=202 "${verify[@]}")
run_fio random "${random[@]}" --fsync=32 --end_fsync=1
copy_out "$work/random"
restart_node
copy_out "$work/restarted"
compare_images "$work/random" "$work/restarted"
run_fio random-restart "${random[@]}" --verify_only=1

run_fio trimwrite --rw=trimwrite --size=512k --end_fsync=1 "${verify[@]}" --randseed=303
copy_out "$work/before-trim"
run_fio randtrim --rw=randtrim --size=512k --randseed=404
python3 - "$uri" <<'PY'
import ctypes as c
import sys

nbd = c.CDLL("libnbd.so.0")
nbd.nbd_create.restype = c.c_void_p
nbd.nbd_get_error.restype = c.c_char_p
nbd.nbd_close.restype = None
handle = c.c_void_p(nbd.nbd_create())
if not handle:
    raise SystemExit(nbd.nbd_get_error())
try:
    if nbd.nbd_connect_uri(handle, sys.argv[1].encode()) or nbd.nbd_flush(handle, 0) or nbd.nbd_shutdown(handle, 0):
        raise SystemExit(nbd.nbd_get_error())
finally:
    nbd.nbd_close(handle)
PY
restart_node
copy_out "$work/trimmed"
python3 - "$work/before-trim" "$work/trimmed" <<'PY'
import pathlib
import sys

before, after = (pathlib.Path(p).read_bytes() for p in sys.argv[1:])
size = 512 * 1024
if any(not any(before[i:i + 4096]) for i in range(0, size, 4096)):
    raise SystemExit("trim target contained an empty block")
if after != bytes(size) + before[size:]:
    raise SystemExit("trim failed to clear exactly the requested range")
PY
stop_node
echo "randtrim: zeroes and untouched suffix verified after restart"
