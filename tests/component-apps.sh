#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname -- "$0")/.."

# Validate app wiring; Snix uses Linux-only import-from-derivation.

nix eval --impure --expr '
  let
    f = builtins.getFlake ("path:" + toString ./.);
    apps = f.apps.x86_64-linux;
    pkgs = f.packages.x86_64-linux;
  in
    assert pkgs.guest-boot-artifacts.drvPath == (f.lib.supervm.mkBootArtifacts { system = "x86_64-linux"; }).drvPath;

    assert apps.vmm.type == "app";
    assert apps.snix.type == "app";
    assert apps.vmm.program == "${pkgs.crosvm-super}/bin/crosvm";
    assert builtins.currentSystem != "x86_64-linux" || apps.snix.program == "${pkgs.snix}/bin/snix";
    assert !(f.apps ? aarch64-linux);
    true
'
