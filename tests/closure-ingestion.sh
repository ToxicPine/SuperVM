#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname -- "$0")/.." && pwd)
source "$root/super/cli/arguments.sh"
source "$root/super/cli/prepare.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
imported_closures_dir="$work/markers"
metadata_index_dirty="$work/dirty"
pending_closure_marker=
system=/nix/store/test-system
mkdir "$imported_closures_dir"
# Coverage recovery independent of the Nix/Snix transport.
flock() { :; }
sha256sum() { cat >/dev/null; printf 'closure-id  -\n'; }
nix() { printf '%s\n' "$system"; }
snix() {
  [[ $(cat) == "$system" ]]
  printf 'upload\n' >>"$work/uploads"
  [[ ${reject:-false} == false ]]
}
marker="$imported_closures_dir/closure-id.closure"
if (reject=true; ensure_system_ingested); then
  echo 'expected ingestion to fail' >&2
  exit 1
fi
[[ ! -e $marker && ! -e $metadata_index_dirty ]]
ensure_system_ingested
[[ $(<"$marker") == "$system" && -f $metadata_index_dirty ]]
ensure_system_ingested
[[ $(wc -l <"$work/uploads") -eq 2 ]]
