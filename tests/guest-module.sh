#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname -- "$0")/.."

nix eval --impure --expr '
  let
    f = builtins.getFlake ("path:" + toString ./.);
    evaluate = system: mode: (f.inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      modules = [
        f.nixosModules.overlayStore
        {
          supervm = {
            enable = true;
            dataDir = "/state";
            dax.mode = mode;
          };
          system.stateVersion = "24.05";
        }
      ];
    }).config;
    check = system: mode:
      let
        cfg = evaluate system mode;
        fs = cfg.fileSystems;
        daemon = cfg.systemd.services.nix-daemon;
      in
        cfg.boot.initrd.systemd.enable
        && fs."/".fsType == "tmpfs"
        && fs."/state".device == "/dev/vda"
        && fs."/state".fsType == "ext4"
        && fs."/state".neededForBoot
        && fs."/lower-store/store".fsType == "virtiofs"
        && fs."/lower-store/store".neededForBoot
        && builtins.elem "ro" fs."/lower-store/store".options
        && builtins.elem "dax=${mode}" fs."/lower-store/store".options
        && fs."/nix/store".neededForBoot
        && fs."/nix/store".overlay.upperdir == "/state/upper-store"
        && fs."/nix/store".overlay.workdir == "/state/work"
        && fs."/nix/store".overlay.lowerdir == [ "/lower-store/store" ]
        && builtins.elem "supervm-lower-store.socket" daemon.requires
        && builtins.elem "local-overlay-store" cfg.nix.settings.extra-experimental-features
        && f.inputs.nixpkgs.lib.hasInfix "state=%%2Fstate%%2Fnix-state"
          (builtins.elemAt daemon.serviceConfig.ExecStart 1);
  in assert builtins.all (system:
    builtins.all (check system) [ "never" "inode" "always" ]
  ) [ "x86_64-linux" "aarch64-linux" ]; true'
