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
    exampleBoot = system: f.lib.supervm.mkBootArtifacts {
      configuration = f.lib.supervm.exampleGuestFor system;
    };
    noDax = system: f.lib.supervm.mkBootArtifacts {
      configuration = f.lib.supervm.exampleGuestFor system;
      daxMode = "never";
    };
    noDaxX86 = noDax "x86_64-linux";
    noDaxArm = (noDax "aarch64-linux").bootDescriptor;
  in
    assert pkgs.guest-boot-artifacts.drvPath == (exampleBoot "x86_64-linux").drvPath;
    assert boot.daxMode == "inode";
    assert boot.requiredHostPageBytes == 4096 && boot.guestPageBytes == 4096;
    assert boot.daxAllocationBytes == 65536;
    assert noDaxX86.bootDescriptor.daxAllocationBytes == null;
    assert noDaxArm.requiredHostPageBytes == 4096 && noDaxArm.guestPageBytes == 4096;

    assert noDaxX86.bootDescriptor.daxMode == "never";
    assert noDaxX86.bootDescriptor.sealing == boot.sealing;
    assert noDaxX86.drvPath != pkgs.guest-boot-artifacts.drvPath;

    assert !boot.storeOnDisk;
    assert builtins.length boot.volumes == 1;
    assert state.initialSizeMiB == 4096 && state.fsType == "ext4";
    assert !state.readOnly && !(state ? image);
    assert builtins.attrNames apps == [ "snix" "vmm" ];
    assert builtins.attrNames pkgs == [ "guest-boot-artifacts" "snix" "vmm" ];
    assert builtins.attrNames f.checks.aarch64-linux == [ "snix" "snix-castore-fs" "vmm" ];
    assert builtins.all (system:
      let
        packages = f.packages.${system};
        apps = f.apps.${system};
      in builtins.attrNames apps == [ "snix" "vmm" ] &&
        builtins.attrNames packages == builtins.attrNames pkgs &&
        apps.vmm.type == "app" && apps.vmm.program == "${packages.vmm}/bin/crosvm" &&
        apps.snix.type == "app" &&
        (builtins.currentSystem != system || apps.snix.program == "${packages.snix}/bin/snix")
    ) [ "x86_64-linux" "aarch64-linux" ];
    assert f.packages.aarch64-linux.guest-boot-artifacts.bootDescriptor.daxMode == "inode";
    assert f.packages.aarch64-linux.guest-boot-artifacts.bootDescriptor.daxAllocationBytes == 65536;
    assert f.packages.aarch64-linux.guest-boot-artifacts.bootDescriptor.requiredHostPageBytes == 4096;
    assert f.packages.aarch64-linux.guest-boot-artifacts.bootDescriptor.sealing == "guest-report-text-v1";
    assert pkgs.vmm.version == f.packages.aarch64-linux.vmm.version;
    true
'
