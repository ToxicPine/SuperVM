#!/usr/bin/env bash
# Use the packaged Snix executable, or set SNIX_STORE for a crate-local build.
set -euo pipefail
snix_store=("${SNIX:-snix}" store)
if [[ -n ${SNIX_STORE:-} ]]; then
  snix_store=("$SNIX_STORE")
fi
umask 077
work=$(mktemp -d /tmp/supervm-upload-signatures.XXXXXX)
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/blobs" "$work/chunks"
export BLOB_STORE_ADDR="objectstore+file:$work/blobs"
export CHUNK_STORE_ADDR="objectstore+file:$work/chunks"
export DIRECTORY_SERVICE_ADDR="redb:$work/dirs.redb"
export PATH_INFO_SERVICE_ADDR="redb:$work/paths.redb"

printf 'SuperVM upload signature integration fixture\n' >"$work/content"
root=$(nix --extra-experimental-features nix-command store add-path "$work/content")
# Sign a disposable binary-cache copy; don't alter signatures in the local Nix store.
# Use the same name for both keys so the wrong-key test checks the signature bytes.
nix-store --generate-binary-cache-key supervm-test-1 "$work/signing-key" "$work/trusted-key"
nix-store --generate-binary-cache-key supervm-test-1 "$work/other-signing-key" "$work/other-key"
cache="file://$work/cache"
nix --extra-experimental-features nix-command copy --to "$cache?secret-key=$work/signing-key" "$root"
nix --extra-experimental-features nix-command path-info --store "$cache" \
  --json --json-format 1 --recursive "$root" >"$work/signed.json"
python3 - "$work" <<'PY'
import json
import pathlib
import sys

work = pathlib.Path(sys.argv[1])
signed = json.loads((work / 'signed.json').read_text())
entries = signed if isinstance(signed, list) else list(signed.values())
assert len(entries) == 1 and entries[0]['signatures'], 'cache did not produce a signature'
entries[0]['narSize'] += 1
(work / 'tampered.json').write_text(json.dumps(signed))
entries[0]['narSize'] -= 1
entries[0]['signatures'] = []
(work / 'unsigned.json').write_text(json.dumps(signed))
PY

trusted_key=$(cat "$work/trusted-key")
other_key=$(cat "$work/other-key")
expect_denied() {
  local key=$1 manifest=$2
  if "${snix_store[@]}" upload --require-signature-key "$key" reference-graph "$manifest" >"$work/error" 2>&1; then
    echo "incorrectly accepted signature for ${manifest##*/}" >&2
    exit 1
  fi
  grep -F 'no trusted NAR signature' "$work/error"
}
expect_denied "$trusted_key" "$work/unsigned.json"
expect_denied "$other_key" "$work/signed.json"
expect_denied "$trusted_key" "$work/tampered.json"
"${snix_store[@]}" upload --require-signature-key "$trusted_key" reference-graph "$work/signed.json"
"${snix_store[@]}" upload --require-signature-key "$trusted_key" reference-graph "$work/signed.json"
# A PathInfo hit must not bypass the policy even if all non-signature fields match.
expect_denied "$trusted_key" "$work/unsigned.json"
