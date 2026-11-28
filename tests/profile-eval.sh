#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
source_path=$(nix eval --impure --raw --expr '
  (builtins.getFlake ("path:" + toString ./.)).inputs.nixpkgs.outPath')
cat >"$work/flake.nix" <<PROFILE
{
  outputs = { self }: {
    nixosConfigurations.fixture =
      (builtins.getFlake "path:$source_path").lib.nixosSystem {
        system = "x86_64-linux";
        modules = [ {
          system.stateVersion = "24.05";
          microvm.mem = 1024;
          microvm.vcpu = 2;
          supervm.stateVolumeMiB = 8192;
          microvm.interfaces = [ {
            type = "tap";
            id = "svm-test";
            mac = "02:00:00:00:00:01";
          } ];
        } ];
      };
  };
}
PROFILE
drv=$(PROFILE="path:$work" nix eval --impure --raw --expr '
  let f = builtins.getFlake ("path:" + toString ./.);
  in (f.lib.supervm.mkRunner {
    upperStoreDir = "/var/lib/supervm/fixture";
    lowerStoreFsSocket = "/run/supervm/fixture.sock";
    profile = { flakeRef = builtins.getEnv "PROFILE"; attribute = "fixture"; };
  }).drvPath')
script=$(nix derivation show "$drv" | jq -er '
  .derivations[] | (.inputs.drvs // .inputDrvs) | keys[] | select(endswith("-microvm-run.drv"))')
[[ $script == /* ]] || script="/nix/store/$script"
nix derivation show "$script" | jq -er '.derivations[].env.text' >"$work/run"
grep -Fq 'truncate -s 8192M' "$work/run"
grep -Fq 'tap-name=svm-test' "$work/run"
grep -Fq -- 'run -m 1024 -c 2' "$work/run"
