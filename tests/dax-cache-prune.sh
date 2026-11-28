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

[[ $(store dax-cache-prune "$cache") == 'dry_run entries=1 logical_bytes=4' ]]
[[ -f "$cache/$digest" ]]
[[ $(store dax-cache-prune "$cache" --all-vms-stopped) == 'pruned entries=1 logical_bytes=4' ]]
[[ ! -e "$cache/$digest" && -L "$cache/$link_digest" && -f "$cache/unrelated" ]]
[[ $(cat "$work/target") == keep ]]
[[ $(store dax-cache-prune "$cache" --all-vms-stopped) == 'pruned entries=0 logical_bytes=0' ]]
