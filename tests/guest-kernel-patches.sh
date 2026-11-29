#!/usr/bin/env bash
# Check that the seal patch applies to the exact pinned Linux source, without a Linux builder.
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
  "$prefix/init/main.c" "$prefix/init/Makefile" "$prefix/init/Kconfig" \
  "$prefix/arch/arm64/Kconfig" \
  "$prefix/arch/x86/Kconfig" "$prefix/arch/x86/kernel/alternative.c"
patch=guest/patches/0003-supervm-direct-boot-sealing.patch
git -C "$work" apply --check "$PWD/$patch"
printf 'Applies to %s: %s\n' "$prefix" "$patch"
