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

# These commands are intentionally sequential: the serving process owns the
# local database handles once it starts.
nix path-info --json --json-format 1 --recursive "$root" |
  snix store upload reference-graph -
snix store index "$state/index"
test -s "$state/index"

snix store virtiofs --closure-root "$root" \
  --metadata-index "$state/index" --ready-file "$state/fs.ready" --tag snix "$state/fs.sock" >"$state/log" 2>&1 &
pid=$!
for ((attempt=0; attempt<100; attempt++)); do
  if [[ -S "$state/fs.sock" && -f "$state/fs.ready" ]] &&
     IFS= read -r marker <"$state/fs.ready" && [[ $marker == ready ]] && kill -0 "$pid" 2>/dev/null; then
    echo 'PASS: local Snix ingestion, index creation and scoped worker socket'
    exit 0
  fi
  kill -0 "$pid" 2>/dev/null || break
  sleep .1
done
cat "$state/log" >&2
exit 1
