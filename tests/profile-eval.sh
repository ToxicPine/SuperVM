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
          supervm.stateVolumeMiB = 8192;
        } ];
      };
  };
}
PROFILE
PROFILE="path:$work" nix eval --impure --json --expr '
  let
    f = builtins.getFlake ("path:" + toString ./.);
    guest = builtins.getFlake (builtins.getEnv "PROFILE");
  in (f.lib.supervm.mkBootArtifacts {
    configuration = guest.nixosConfigurations.fixture;
    daxMode = "never";
  }).bootDescriptor' | jq -e '
    .architecture == "x86_64-linux" and .daxMode == "never" and
    (.volumes | length) == 1 and .volumes[0].initialSizeMiB == 8192 and
    (.volumes[0] | has("image") | not)'
