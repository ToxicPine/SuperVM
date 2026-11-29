#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname -- "$0")/.."

# Validate app wiring; Snix uses Linux-only import-from-derivation.

nix eval --impure --expr '
  let
    f = builtins.getFlake ("path:" + toString ./.);
    apps = f.apps.x86_64-linux;
    pkgs = f.packages.x86_64-linux;
    boot = pkgs.guest-boot-artifacts.bootDescriptor;
    state = builtins.head boot.volumes;
  in
    assert pkgs.guest-boot-artifacts.drvPath == (f.lib.supervm.mkBootArtifacts { system = "x86_64-linux"; }).drvPath;

    assert boot.daxMode == "inode";
    assert boot.requiredHostPageBytes == 4096 && boot.guestPageBytes == 4096;
    assert boot.daxAllocationBytes == 65536;
    assert pkgs.guest-boot-artifacts-no-dax.bootDescriptor.daxAllocationBytes == null;
    assert (f.lib.supervm.mkBootArtifacts {
      system = "aarch64-linux";
      daxMode = "never";
    }).bootDescriptor.requiredHostPageBytes == null;
    assert (f.lib.supervm.mkBootArtifacts {
      system = "aarch64-linux";
      daxMode = "never";
    }).bootDescriptor.guestPageBytes == 4096;

    assert pkgs.guest-boot-artifacts-no-dax.bootDescriptor.daxMode == "never";
    assert pkgs.guest-boot-artifacts-no-dax.bootDescriptor.sealing == boot.sealing;
    assert pkgs.guest-boot-artifacts-no-dax.drvPath != pkgs.guest-boot-artifacts.drvPath;

    assert !boot.storeOnDisk;
    assert builtins.length boot.volumes == 1;
    assert state.initialSizeMiB == 4096 && state.fsType == "ext4";
    assert !state.readOnly && !(state ? image);
    assert builtins.attrNames apps == [ "snix" "vmm" ];
    assert !(pkgs ? supervm);
    assert apps.vmm.type == "app";
    assert apps.snix.type == "app";
    assert apps.vmm.program == "${pkgs.crosvm-super}/bin/crosvm";
    assert builtins.currentSystem != "x86_64-linux" || apps.snix.program == "${pkgs.snix}/bin/snix";
    assert !(f.apps ? aarch64-linux);
    true
'
