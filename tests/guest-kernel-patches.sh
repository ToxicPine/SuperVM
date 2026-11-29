#!/usr/bin/env bash
# Check both seal hooks against the exact pinned Linux source without a Linux builder.
set -euo pipefail
cd "$(dirname -- "$0")/.."
source_path=${1:-$(nix build --no-link --print-out-paths --impure --expr '
  let f = builtins.getFlake ("path:" + toString ./.);
  in f.inputs.nixpkgs.legacyPackages.aarch64-linux.linux_latest.src
')}
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
prefix=$(basename "$source_path" | sed -E 's/^[a-z0-9]{32}-//; s/\.tar\.xz$//')
tar -xf "$source_path" -C "$work" --strip-components=1 \
  "$prefix/init/main.c" "$prefix/arch/x86/Kconfig" "$prefix/arch/x86/kernel/alternative.c"
for patch in nixos/guest-kernel-patches/000{3,4}-*.patch; do
  git -C "$work" apply --check "$PWD/$patch"
  printf 'Applies to %s: %s\n' "$prefix" "$patch"
done
