#!/usr/bin/env bash
# Build identical metadata indexes over an ingested local store, without FUSE.
set -euo pipefail
snix_store=${SNIX_STORE:-snix-store}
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
  "$snix_store" upload reference-graph -
"$snix_store" index "$work/index"
"$snix_store" index "$work/rebuilt"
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
