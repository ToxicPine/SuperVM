#!/usr/bin/env bash
# Build identical metadata indexes over an ingested local store, without FUSE.
set -euo pipefail
snix_store=("${SNIX:-snix}" store)
if [[ -n ${SNIX_STORE:-} ]]; then
  snix_store=("$SNIX_STORE")
fi
umask 077
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/blobs" "$work/chunks" "$work/tree"
export BLOB_STORE_ADDR="objectstore+file:$work/blobs"
export CHUNK_STORE_ADDR="objectstore+file:$work/chunks"
export DIRECTORY_SERVICE_ADDR="redb:$work/dirs.redb"
export PATH_INFO_SERVICE_ADDR="redb:$work/paths.redb"
printf 'offline index fixture\n' >"$work/tree/data"
root=$(nix --extra-experimental-features nix-command store add-path "$work/tree")
nix --extra-experimental-features nix-command path-info --json --json-format 1 --recursive "$root" |
  "${snix_store[@]}" upload reference-graph -
"${snix_store[@]}" index "$work/index"
"${snix_store[@]}" index "$work/rebuilt"
cmp "$work/index" "$work/rebuilt"
"${PYTHON:-python3}" - "$work/index" "${root##*/}" <<'PY'
from pathlib import Path
import struct
import sys

data = Path(sys.argv[1]).read_bytes()
assert data[:8] == b"SNIXMIX1"
assert struct.unpack_from("<Q", data, 104)[0] == len(data)
assert sys.argv[2].encode() in data
assert b"data" in data
PY

# Force the predictable temporary name to be occupied before exec. The
# publisher must fail without opening it or replacing the current index.
printf 'do not modify\n' >"$work/unrelated"
if bash -c '
    ln -s "$1/unrelated" "$1/index.index.tmp.$$"
    exec "$2" index "$1/index"
  ' _ "$work" "${snix_store[@]}" >"$work/collision.log" 2>&1; then
  echo 'index publication accepted a stale temporary symlink' >&2
  exit 1
fi
test "$(cat "$work/unrelated")" = 'do not modify'
cmp "$work/index" "$work/rebuilt"

# A failed rename must remove the temporary file this invocation created.
mkdir "$work/occupied"
if "${snix_store[@]}" index "$work/occupied" >"$work/rename.log" 2>&1; then
  echo 'index publication replaced a directory' >&2
  exit 1
fi
compgen -G "$work/occupied.index.tmp.*" >/dev/null && {
  echo 'failed publication leaked a temporary file' >&2
  exit 1
}
test -d "$work/occupied"
