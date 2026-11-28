#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

runner() {
  SYSTEM=$1 MODE=$2 nix eval --impure --raw --expr '
    let f = builtins.getFlake ("path:" + toString ./.);
    in (f.lib.supervm.mkRunner {
      system = builtins.getEnv "SYSTEM";
      daxMode = builtins.getEnv "MODE";
      upperStoreDir = "/var/lib/supervm/fixture";
      lowerStoreFsSocket = "/run/supervm/fixture.sock";
    }).buildCommand'
}

runner x86_64-linux inode >"$work/x86"
runner aarch64-linux never >"$work/arm"
grep -Fq 'private-boot-v1' "$work/x86"
grep -Fq 'private-boot-v1' "$work/arm"
grep -Fq "x86_64-linux > \"\$out/share/microvm/guest-system\"" "$work/x86"
grep -Fq "aarch64-linux > \"\$out/share/microvm/guest-system\"" "$work/arm"
grep -Fq "printf '%s\\n' never" "$work/arm"
for mode in inode always; do
  if runner aarch64-linux "$mode" >"$work/rejection" 2>&1; then
    echo "ARM64 unexpectedly accepted DAX policy $mode" >&2
    exit 1
  fi
  grep -Fq 'ARM64 development boot requires explicit' "$work/rejection"
done
nix eval --impure --json --expr '
  let f = builtins.getFlake ("path:" + toString ./.);
  in assert !(f.packages ? aarch64-linux); true' | grep -Fxq true

artifacts() {
  SYSTEM=$1 nix eval --impure --raw --expr '
    let f = builtins.getFlake ("path:" + toString ./.);
    in (f.lib.supervm.mkBootArtifacts {
      system = builtins.getEnv "SYSTEM";
      daxMode = "never";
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
