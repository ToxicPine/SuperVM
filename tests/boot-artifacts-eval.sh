#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT


artifacts() {
  SYSTEM=$1 MODE=${2:-never} nix eval --impure --raw --expr '
    let f = builtins.getFlake ("path:" + toString ./.);
    in (f.lib.supervm.mkBootArtifacts {
      configuration = f.lib.supervm.exampleGuestFor (builtins.getEnv "SYSTEM");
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
grep -Fq '/vmlinux ' "$work/boot-x86"
grep -Fq '/Image ' "$work/boot-arm"
! grep -Fq -- '-supervm-sealed-x86-kernel' "$work/boot-x86"
! grep -Fq '"$out/ranges.json"' "$work/boot-x86"
! grep -Fq '"$out/ranges.json"' "$work/boot-arm"

for mode in inode always; do
  artifacts aarch64-linux "$mode" >"$work/boot-arm-$mode"
  grep -Fq '"$out/boot.json"' "$work/boot-arm-$mode"
  ! grep -Fq '"$out/ranges.json"' "$work/boot-arm-$mode"
done
