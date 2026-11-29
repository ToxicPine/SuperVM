#!/usr/bin/env bash
# Linux developer smoke test: patched snix on PATH and a realized Nix root.
# Uses direct local storage composition with no gRPC daemon or crosvm.
set -euo pipefail
root=${1:?usage: direct-sandbox-store.sh /nix/store/realized-root}
[[ $root == /nix/store/* && -e $root ]]
umask 077
state=$(mktemp -d /tmp/sv-store.XXXXXXXX)
pid=
cleanup() {
  if [[ -n $pid ]]; then
    kill "$pid" 2>/dev/null || :
    wait "$pid" || :
  fi
  rm -rf -- "$state"
}
trap cleanup EXIT
mkdir "$state/blobs" "$state/chunks"
export BLOB_STORE_ADDR="objectstore+file:$state/blobs"
export CHUNK_STORE_ADDR="objectstore+file:$state/chunks"
export DIRECTORY_SERVICE_ADDR="redb:$state/dirs.redb"
export PATH_INFO_SERVICE_ADDR="redb:$state/paths.redb"

# Reject an omitted closure before publishing an endpoint or touching DAX.
"${PYTHON:-python3}" - "$state" <<'PYTEST'
from pathlib import Path
import subprocess
import sys

state = Path(sys.argv[1])
socket, ready, cache = (state / name for name in ("unscoped.sock", "unscoped.ready", "unscoped-dax"))
result = subprocess.run(
    ["snix", "store", "virtiofs", "--ready-file", ready, "--dax-backing-dir", cache, socket],
    capture_output=True, text=True, timeout=8,
)
assert result.returncode == 2 and "--closure-root" in result.stderr, result.stderr
assert not any(p.exists() for p in (socket, ready, cache))
PYTEST

# These commands are intentionally sequential: the serving process owns the
# local database handles once it starts.
nix path-info --json --json-format 1 --recursive "$root" |
  snix store upload reference-graph -
snix store index "$state/index"
test -s "$state/index"

# Drive the actual worker's inherited supervisor pipe with and without an activation byte.
"${PYTHON:-python3}" - "$state" "$root" <<'PYTEST'
from pathlib import Path
import subprocess
import sys
import time

state, root = Path(sys.argv[1]), sys.argv[2]
for activate in (False, True):
    endpoint = state / f"gate-{activate}.sock"
    marker = endpoint.with_suffix(".ready")
    with (endpoint.with_suffix(".log")).open("w+") as log, subprocess.Popen(
        ["snix", "store", "virtiofs", "--closure-root", root, "--supervised",
         "--ready-file", marker, endpoint], stdin=subprocess.PIPE, stdout=log, stderr=log,
    ) as worker:
        try:
            deadline = time.monotonic() + 10
            while not marker.exists() and worker.poll() is None and time.monotonic() < deadline:
                time.sleep(.02)
            assert marker.read_bytes() == b"ready\n" and endpoint.is_socket()
            if activate:
                worker.stdin.write(b"\x01")
                worker.stdin.flush()
            worker.stdin.close()
            assert worker.wait(timeout=3) == 1
        except Exception:
            log.seek(0)
            print(log.read(), file=sys.stderr)
            if worker.poll() is None:
                worker.kill()
            raise
PYTEST

printf keep >"$state/occupied.sock"
if snix store virtiofs --closure-root "$root" --ready-file "$state/occupied.ready" \
  "$state/occupied.sock" >"$state/collision.log" 2>&1; then
  echo "virtio-fs accepted an occupied endpoint path" >&2
  exit 1
fi
test "$(cat "$state/occupied.sock")" = keep
test ! -e "$state/occupied.ready"

printf keep >"$state/existing.ready"
status=0
timeout --kill-after=2s 8s snix store virtiofs --closure-root "$root" \
  --ready-file "$state/existing.ready" "$state/unpublished.sock" \
  >"$state/marker-collision.log" 2>&1 || status=$?
if [[ $status != 1 ]]; then
  cat "$state/marker-collision.log" >&2
  echo "expected virtio-fs to promptly reject an occupied marker, got status $status" >&2
  exit 1
fi
test "$(cat "$state/existing.ready")" = keep
test ! -e "$state/existing.ready.staging"

snix store virtiofs --closure-root "$root" \
  --metadata-index "$state/index" --dax-backing-dir "$state/dax" --dax-cache-domain smoke --ready-file "$state/fs.ready" --tag snix "$state/fs.sock" >"$state/log" 2>&1 &
pid=$!
for ((attempt=0; attempt<100; attempt++)); do
  if [[ -S "$state/fs.sock" && -f "$state/fs.ready" ]] &&
     IFS= read -r marker <"$state/fs.ready" && [[ $marker == ready ]] && kill -0 "$pid" 2>/dev/null; then
    if snix store dax-cache-prune "$state/dax/domain-smoke" >"$state/prune.log" 2>&1; then
      echo 'FAIL: maintenance acquired a live worker cache' >&2
      exit 1
    fi
    grep -F 'DAX cache is in use by a worker or maintenance process' "$state/prune.log"
    kill "$pid"
    wait "$pid" || :
    pid=
    test "$(snix store dax-cache-prune "$state/dax/domain-smoke")" = 'dry_run entries=0 logical_bytes=0 staging_entries=0 staging_logical_bytes=0'

    echo 'PASS: local Snix ingestion, index creation, scoped worker readiness and DAX lease lifecycle'
    exit 0
  fi
  kill -0 "$pid" 2>/dev/null || break
  sleep .1
done
cat "$state/log" >&2
exit 1
