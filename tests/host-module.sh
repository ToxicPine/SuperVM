#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname -- "$0")/.."
nix eval --impure --json --expr '
  let f = builtins.getFlake ("path:" + toString ./.);
      evaluate = managedStore: (f.inputs.nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [ f.nixosModules.host ({ pkgs, lib, ... }: {
          services.supervm = {
            inherit managedStore;
            snixPackage = lib.mkForce pkgs.hello;
            launcherPackage = lib.mkForce pkgs.hello;
            guests.fixture = {
              stateDirectory = "/srv/state with spaces";
              memoryMaxMiB = 1536;
              cpuQuotaPercent = 175;
              tasksMax = 128;
            };
            guests.unlimited.stateDirectory = "/srv/unlimited";
          };
        }) ];
      }).config;
      cfg = evaluate true;
      disabled = evaluate false;
      unit = cfg.systemd.user.services.supervm-guest-fixture;
  in {
    inherit (unit) script after bindsTo;
    mode = unit.environment.SUPERVM_STORE_MODE;
    kill = unit.serviceConfig.KillMode;
    resources = builtins.intersectAttrs {
      MemoryAccounting = null; CPUAccounting = null; IOAccounting = null;
      TasksAccounting = null; MemoryMax = null; CPUQuota = null; TasksMax = null;
    } unit.serviceConfig;
    hasLimitByDefault = cfg.systemd.user.services.supervm-guest-unlimited.serviceConfig ? MemoryMax;
    storeMode = cfg.systemd.user.services.supervm-store.serviceConfig.RuntimeDirectoryMode;
    rejectsUnmanaged = builtins.any (a: !a.assertion &&
      a.message == "services.supervm.guests requires services.supervm.managedStore.") disabled.assertions;
  }' | jq -e '
    .after == ["supervm-store.service"] and .bindsTo == .after and
    .mode == "managed" and .kill == "mixed" and .storeMode == "0700" and
    .resources == {MemoryAccounting:true, CPUAccounting:true, IOAccounting:true,
      TasksAccounting:true, MemoryMax:"1536M", CPUQuota:"175%", TasksMax:128} and
    (.hasLimitByDefault | not) and .rejectsUnmanaged and (.script | contains("launch -- '\''/srv/state with spaces'\''"))'
