#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname -- "$0")/.."
nix eval --impure --json --expr '
  let f = builtins.getFlake ("path:" + toString ./.);
      evaluate = enabled: (f.inputs.nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [ f.nixosModules.host ({ pkgs, lib, ... }: {
          services.supervm = {
            managedStore = enabled;
            sharedCidPool = enabled;
            snixPackage = lib.mkForce pkgs.hello;
          };
        }) ];
      }).config.systemd;
      on = evaluate true;
      off = evaluate false;
      store = on.user.services.supervm-store.serviceConfig;
  in {
    inherit (store) ExecStart RuntimeDirectoryMode;
    pool = builtins.filter (r: builtins.match ".* /run/supervm-cids.*" r != null) on.tmpfiles.rules;
    absent = !(off.user.services ? supervm-store);
  }' | jq -e '
    .RuntimeDirectoryMode == "0700" and .absent and
    (.ExecStart | contains("/bin/snix store daemon")) and
    (.pool | length) == 257 and
    (.pool | index("f /run/supervm-cids/1024 0444 root root -")) != null and
    (.pool | index("f /run/supervm-cids/1279 0444 root root -")) != null'
