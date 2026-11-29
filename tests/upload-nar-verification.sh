#!/usr/bin/env bash
# Use the packaged Snix executable, or set SNIX_STORE for a crate-local build.
set -euo pipefail
snix_store=("${SNIX:-snix}" store)
if [[ -n ${SNIX_STORE:-} ]]; then
  snix_store=("$SNIX_STORE")
fi
umask 077
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/blobs" "$work/chunks"
export BLOB_STORE_ADDR="objectstore+file:$work/blobs"
export CHUNK_STORE_ADDR="objectstore+file:$work/chunks"
export DIRECTORY_SERVICE_ADDR="redb:$work/dirs.redb"
export PATH_INFO_SERVICE_ADDR="redb:$work/paths.redb"

printf 'SuperVM NAR verification fixture\n' >"$work/content"
root=$(nix --extra-experimental-features nix-command store add-path "$work/content")
nix --extra-experimental-features nix-command path-info \
  --json --json-format 1 --recursive "$root" >"$work/valid.json"
python3 - "$work/valid.json" >"$work/invalid.json" <<'PY'
import json
import sys

with open(sys.argv[1]) as source:
    manifest = json.load(source)
for metadata in (manifest if isinstance(manifest, list) else manifest.values()):
    metadata["narSize"] += 1
json.dump(manifest, sys.stdout)
PY

if "${snix_store[@]}" upload reference-graph "$work/invalid.json" >"$work/error" 2>&1; then
  echo 'incorrectly accepted NAR size mismatch' >&2
  exit 1
fi
grep -F 'ingested NAR size or hash does not match metadata' "$work/error"
# A wrong PathInfo would block the corrected upload as a metadata conflict.
"${snix_store[@]}" upload reference-graph "$work/valid.json"
"${snix_store[@]}" upload reference-graph "$work/valid.json"
