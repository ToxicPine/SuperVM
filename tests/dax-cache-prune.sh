#!/usr/bin/env bash
# CLI smoke test, independent of a running store or VMM.
set -euo pipefail
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
store() {
  if [[ -n ${SNIX_STORE:-} ]]; then
    "$SNIX_STORE" "$@"
  else
    snix store "$@"
  fi
}

cache="$work/cache"
mkdir -p "$cache/.locks"
printf -v digest '%064d' 1
printf -v link_digest '%064d' 2
printf 'data' >"$cache/$digest"
printf 'keep' >"$work/target"
ln -s "$work/target" "$cache/$link_digest"
printf 'keep' >"$cache/unrelated"
printf "part" >"$cache/.locks/f.tmp"
touch "$cache/.locks/f"


[[ $(store dax-cache-prune "$cache") == 'dry_run entries=1 logical_bytes=4 staging_entries=1 staging_logical_bytes=4' ]]
[[ -f "$cache/$digest" && -f "$cache/.locks/f.tmp" ]]
[[ $(store dax-cache-prune "$cache" --all-vms-stopped) == 'pruned entries=1 logical_bytes=4 staging_entries=1 staging_logical_bytes=4' ]]
[[ ! -e "$cache/$digest" && -L "$cache/$link_digest" && -f "$cache/unrelated" ]]
[[ $(cat "$work/target") == keep ]]
[[ ! -e "$cache/.locks/f.tmp" && -f "$cache/.locks/f" ]]

[[ $(store dax-cache-prune "$cache" --all-vms-stopped) == 'pruned entries=0 logical_bytes=0 staging_entries=0 staging_logical_bytes=0' ]]
