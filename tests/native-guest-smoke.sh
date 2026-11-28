#!/usr/bin/env bash
# Run inside a booted development guest with the default lower-store paths.
set -euo pipefail

lower=/lower-store/store
credential=/run/supervm-private/metadata
remote=unix:///lower-store/socket
system=$(readlink -f /run/current-system)

printf 'guest architecture: %s\nguest page size: %s\n' "$(uname -m)" "$(getconf PAGESIZE)"
[[ $(findmnt -n -M "$lower" -o FSTYPE) == virtiofs ]]
findmnt -n -M "$lower" -o SOURCE,FSTYPE,OPTIONS
[[ $system == /nix/store/* && -f "$lower/${system##*/}/init" ]]
[[ $(stat -c '%u:%a:%s' "$credential") == 0:400:36 ]]
[[ ! -e /supervm-private/metadata ]]
[[ -S /lower-store/socket ]]

# Use the scoped listener directly, not the guest overlay daemon or cache.
nix path-info --store "$remote" "$system"
alias="${system%%-*}-supervm-smoke-alias"
if nix path-info --store "$remote" "$alias"; then
  echo "scope check failed: listener accepted a same-digest alias" >&2
  exit 1
fi
printf 'PASS: guest lower store and authenticated metadata read\n'
