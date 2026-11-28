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
            guests.fixture.stateDirectory = "/srv/state with spaces";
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
    storeMode = cfg.systemd.user.services.supervm-store.serviceConfig.RuntimeDirectoryMode;
    rejectsUnmanaged = builtins.any (a: !a.assertion &&
      a.message == "services.supervm.guests requires services.supervm.managedStore.") disabled.assertions;
  }' | jq -e '
    .after == ["supervm-store.service"] and .bindsTo == .after and
    .mode == "managed" and .kill == "mixed" and .storeMode == "0700" and
    .rejectsUnmanaged and (.script | contains("launch -- '\''/srv/state with spaces'\''"))'
