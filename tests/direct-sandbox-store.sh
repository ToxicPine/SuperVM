#!/usr/bin/env bash
# Linux developer smoke test: bin on PATH, argument is a realized Nix store root.
# Intentionally does not start a VM or make the admin socket guest-accessible.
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
snix store daemon -l "$state/admin.sock" \
  --blob-store-addr "objectstore+file:$state/blobs" \
  --chunk-store-addr "objectstore+file:$state/chunks" \
  --directory-service-addr "redb:$state/dirs.redb" \
  --path-info-service-addr "redb:$state/paths.redb" >"$state/log" 2>&1 &
pid=$!
for ((attempt=0; attempt<100; attempt++)); do
  [[ -S "$state/admin.sock" ]] && break
  kill -0 "$pid" 2>/dev/null || break
  sleep .1
done
if [[ ! -S "$state/admin.sock" ]]; then
  cat "$state/log" >&2
  exit 1
fi
export BLOB_STORE_ADDR="grpc+unix:$state/admin.sock"
export CHUNK_STORE_ADDR="$BLOB_STORE_ADDR"
export DIRECTORY_SERVICE_ADDR="$BLOB_STORE_ADDR"
export PATH_INFO_SERVICE_ADDR="$BLOB_STORE_ADDR"
nix path-info --json --json-format 1 --recursive "$root" |
  snix store upload reference-graph -
snix store index "$state/index"
test -s "$state/index"
