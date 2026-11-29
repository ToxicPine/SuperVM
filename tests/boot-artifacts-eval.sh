#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

nix eval --impure --json --expr '
  let f = builtins.getFlake ("path:" + toString ./.);
  in assert !(f.packages ? aarch64-linux); true' | grep -Fxq true

artifacts() {
  SYSTEM=$1 MODE=${2:-never} nix eval --impure --raw --expr '
    let f = builtins.getFlake ("path:" + toString ./.);
    in (f.lib.supervm.mkBootArtifacts {
      system = builtins.getEnv "SYSTEM";
      daxMode = builtins.getEnv "MODE";
    }).buildCommand'
}
artifacts x86_64-linux >"$work/boot-x86"
artifacts aarch64-linux >"$work/boot-arm"
for file in "$work/boot-x86" "$work/boot-arm"; do
  grep -Fq '"$out/system"' "$file"
  grep -Fq '"$out/base-initrd"' "$file"
  grep -Fq '"$out/boot.json"' "$file"
  grep -Fq '"$out/cmdline"' "$file"

  if grep -Eq 'microvm-run|unused-supervm|state.img' "$file"; then
    echo "runner or host deployment path leaked into boot artifacts" >&2
    exit 1
  fi
done
kernel=$(awk '/\/kernel-image / { print $3 }' "$work/boot-x86")
ranges=$(awk '/\/ranges.json / { print $3 }' "$work/boot-x86")
[[ -n $kernel && -n $ranges && ${kernel%/*} == "${ranges%/*}" ]]
! grep -Fq '"$out/ranges.json"' "$work/boot-arm"

for mode in inode always; do
  if artifacts aarch64-linux "$mode" >"$work/rejection" 2>&1; then
    echo "ARM64 unexpectedly accepted DAX policy $mode" >&2
    exit 1
  fi
  grep -Fq 'ARM64 development boot requires explicit' "$work/rejection"
done
