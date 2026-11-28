#!/usr/bin/env bash
set -euo pipefail
command -v flock >/dev/null || { echo 'SKIP: flock required'; exit 77; }
source "$(dirname -- "$0")/../super/cli/runtime.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
metadata_dir="$work/slots"
metadata_current="$metadata_dir/current"
metadata_index_dirty="$metadata_dir/dirty"
imported_closures_dir="$work/imported"
mkdir -p "$imported_closures_dir" "$metadata_dir"
# Exercise lifecycle independent of the Snix index file format.
snix() { cat "$imported_closures_dir"/*.closure >"$3"; }
printf a >"$imported_closures_dir/a.closure"
select_metadata_index
ensure_metadata_index
old=$metadata_index
exec 3>"$metadata_dir/$metadata_slot/lock"
flock -s 3
printf b >"$imported_closures_dir/b.closure"
touch "$metadata_index_dirty"
ensure_metadata_index
[[ $metadata_index != "$old" && $(<"$old") == a && $(<"$metadata_index") == ab ]]
touch "$metadata_index_dirty"
before=$metadata_index
ensure_metadata_index
[[ $metadata_index == "$before" && -e $metadata_index_dirty ]]
exec 3>&-
ensure_metadata_index
[[ $metadata_index == "$old" && ! -e $metadata_index_dirty ]]

# A partial write must not become the published index.
snix() { printf partial >"$3"; return 1; }
touch "$metadata_index_dirty"
published=$(<"$metadata_current")
if ensure_metadata_index; then
  echo 'partial index build unexpectedly succeeded' >&2
  exit 1
fi
[[ $(<"$metadata_current") == "$published" ]]
[[ $(<"$metadata_index") == ab && -e $metadata_index_dirty ]]

# Exercise the actual file-size limit with a smaller ceiling.
ulimit() { builtin ulimit -f 2; }
snix() { head -c 4096 /dev/zero >"$3.tmp.fixture"; }
if ensure_metadata_index; then
  echo 'oversized index build unexpectedly succeeded' >&2
  exit 1
fi
[[ $(<"$metadata_current") == "$published" ]]
[[ ! -e $metadata_dir/1/index.tmp.fixture ]]
