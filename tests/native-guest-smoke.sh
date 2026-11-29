#!/usr/bin/env bash
# Run inside a booted development guest with the default lower-store paths.
set -euo pipefail

expected_dax=${1:-}
case $expected_dax in
  ''|never|inode|always) ;;
  *) echo "usage: $0 [never|inode|always]" >&2; exit 2 ;;
esac

lower=/lower-store/store
credential=/run/supervm-private/metadata
remote=unix:///lower-store/socket
system=$(readlink -f /run/current-system)

guest_page_size=$(getconf PAGESIZE)
printf 'guest architecture: %s\nguest page size: %s\n' "$(uname -m)" "$guest_page_size"
[[ $guest_page_size == 4096 ]]
[[ $(findmnt -rn -M /data -o SOURCE,FSTYPE) == "/dev/vda ext4" ]]
# There can be a second, read-only NixOS bind of the underlying overlay.
[[ $(findmnt -n -f -M /nix/store -o FSTYPE) == overlay ]]
[[ $(findmnt -n -M "$lower" -o FSTYPE) == virtiofs ]]
findmnt -n -M "$lower" -o SOURCE,FSTYPE,OPTIONS
options=$(findmnt -n -M "$lower" -o OPTIONS)
if [[ -n $expected_dax ]]; then
  # An omitted option is not evidence of the effective DAX mode.
  actual_dax=unreported
  IFS=, read -ra mount_options <<<"$options"
  for option in "${mount_options[@]}"; do
    case $option in
      dax) actual_dax=always ;;
      dax=*) actual_dax=${option#dax=} ;;
    esac
  done
  if [[ $actual_dax != "$expected_dax" ]]; then
    printf 'expected dax=%s, observed dax=%s (%s)\n' "$expected_dax" "$actual_dax" "$options" >&2
    exit 1
  fi
fi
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
# Ensure the endpoint still answers authorized requests after the denial.
nix path-info --store "$remote" "$system"
printf 'PASS: guest lower store and authenticated metadata read\n'
