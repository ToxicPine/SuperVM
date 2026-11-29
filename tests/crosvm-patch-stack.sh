#!/usr/bin/env bash
# Verify the standalone package actually consumes all checked-in patches in order.
set -euo pipefail
cd "$(dirname -- "$0")/../flakes/crosvm"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
for patch in patches/*.patch; do basename -- "$patch"; done | LC_ALL=C sort >"$work/expected"
for system in x86_64-linux aarch64-linux; do
  SYSTEM=$system nix eval --impure --raw --expr '
    let
      f = builtins.getFlake ("path:" + toString ./.);
      p = f.packages.${builtins.getEnv "SYSTEM"}.crosvm-super;
      names = map (patch: baseNameOf (toString patch)) p.patches;
    in builtins.concatStringsSep "\n" (builtins.filter
      (name: builtins.match "[0-9][0-9][0-9][0-9]-.*[.]patch" name != null) names) + "\n"
  ' >"$work/actual"
  diff -u "$work/expected" "$work/actual"
done
