let
  flake = builtins.getFlake ("path:" + toString ../.);
  inherit (flake.inputs.nixpkgs) lib;
  systems = [
    "x86_64-linux"
    "aarch64-linux"
  ];
  modes = [
    "never"
    "inode"
    "always"
  ];

in
{
  components =
    assert builtins.all (
      system:
      let
        inherit (flake) apps packages checks;
        app = apps.${system};
        pkg = packages.${system};
      in
      builtins.attrNames app == [
        "snix"
        "vmm"
      ]
      &&
        builtins.attrNames pkg == [
          "snix"
          "vmm"
        ]
      &&
        builtins.attrNames checks.${system} == [
          "snix"
          "snix-castore-fs"
          "snix-store-cli"
          "snix-supervm-fs"
          "vmm"
        ]
      && app.vmm.type == "app"
      && app.vmm.program == "${pkg.vmm}/bin/crosvm"
      && app.snix.type == "app"
      && (builtins.currentSystem != system || app.snix.program == "${pkg.snix}/bin/snix")
    ) systems;
    assert flake.packages.x86_64-linux.vmm.version == flake.packages.aarch64-linux.vmm.version;
    true;

  vmmPatches =
    let
      expected = builtins.filter (lib.hasSuffix ".patch") (
        builtins.attrNames (builtins.readDir ../vmm/patches)
      );
      applied =
        system:
        builtins.filter (name: builtins.match "[0-9][0-9][0-9][0-9]-.*[.]patch" name != null) (
          map (patch: baseNameOf (toString patch)) flake.packages.${system}.vmm.patches
        );
    in
    assert builtins.all (system: applied system == expected) systems;
    true;

  guestModule =
    let
      check =
        system: mode:
        let
          cfg =
            (lib.nixosSystem {
              inherit system;
              modules = [
                flake.nixosModules.overlayStore
                {
                  supervm.enable = true;
                  supervm.dataDir = "/state";
                  supervm.dax.mode = mode;
                  system.stateVersion = "24.05";
                }
              ];
            }).config;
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
        &&
          lib.hasSuffix "socat STDIO VSOCK-CONNECT:2:5000"
            cfg.systemd.services."supervm-lower-store@".serviceConfig.ExecStart
        && builtins.elem "local-overlay-store" cfg.nix.settings.extra-experimental-features
        && lib.hasInfix "state=%%2Fstate%%2Fnix-state" (builtins.elemAt daemon.serviceConfig.ExecStart 1);
      bundled =
        (lib.nixosSystem {
          system = "x86_64-linux";
          modules = [
            flake.nixosModules.overlayStore
            {
              supervm.enable = true;
              supervm.lowerStoreMetadata = "bundle";
              system.stateVersion = "24.05";
            }
          ];
        }).config;
      bundledDaemon = bundled.systemd.services.nix-daemon;
    in
    assert builtins.all (system: builtins.all (check system) modes) systems;
    # A guest that brings its own lower-store database talks to no host listener.
    assert !(bundled.systemd.sockets ? supervm-lower-store);
    assert !(bundled.systemd.services ? "supervm-lower-store@");
    assert !(builtins.elem "supervm-lower-store.socket" bundledDaemon.requires);
    assert builtins.length bundledDaemon.serviceConfig.ExecStartPre == 1;
    assert builtins.elem "read-only-local-store" bundled.nix.settings.extra-experimental-features;
    assert lib.hasInfix
      "lower-store=local%%3Fstate%%3D%%2Frun%%2Fsupervm-lower-state%%26read-only%%3Dtrue"
      (builtins.elemAt bundledDaemon.serviceConfig.ExecStart 1);
    true;

  hostModule =
    let
      evaluate =
        enabled:
        (lib.nixosSystem {
          system = "x86_64-linux";
          modules = [
            flake.nixosModules.host
            ({ pkgs, ... }: {
              services.supervm = {
                managedStore = enabled;
                sharedCidPool = enabled;
                snixPackage = lib.mkForce pkgs.hello;
              };
            })
          ];
        }).config.systemd;
      on = evaluate true;
      off = evaluate false;
      store = on.user.services.supervm-store.serviceConfig;
      metadata = on.user.services.supervm-metadata;
      pool = builtins.filter (lib.hasInfix " /run/supervm-cids") on.tmpfiles.rules;
    in
    assert store.RuntimeDirectoryMode == "0700";
    assert lib.hasInfix "/bin/snix store daemon" store.ExecStart;
    assert lib.hasInfix "/bin/snix supervm metadata -l vsock:2:5000 --whole-store"
      metadata.serviceConfig.ExecStart;
    assert metadata.requires == [ "supervm-store.service" ];
    assert metadata.environment.PATH_INFO_SERVICE_ADDR == "grpc+unix:%t/supervm-store/store.sock";
    assert !(off.user.services ? supervm-store);
    assert !(off.user.services ? supervm-metadata);
    assert builtins.length pool == 257;
    assert builtins.elem "f /run/supervm-cids/1024 0444 root root -" pool;
    assert builtins.elem "f /run/supervm-cids/1279 0444 root root -" pool;
    true;
}
