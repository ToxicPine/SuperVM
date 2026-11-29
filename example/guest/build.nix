# Build direct-boot inputs from an evaluated NixOS configuration.

{
  lib,
  overlayStoreModule,
  guestKernelFor,
}:

{
  configuration,
  daxMode ? "always",
  # "host" asks the host's metadata endpoint; "bundle" ships a database of this
  # system's closure, for a guest that is given nothing but its own closure.
  lowerStoreMetadata ? "host",
}:

let
  system = sys.pkgs.stdenv.hostPlatform.system;
  isArm64 = system == "aarch64-linux";
  baseInitrd = "${sys.config.system.build.initialRamdisk}/${sys.config.system.boot.loader.initrdFile}";

  sys = configuration.extendModules {
    modules = [
      overlayStoreModule
      (import ./module.nix {
        inherit daxMode lowerStoreMetadata;
        guestKernel = guestKernelFor system;
      })
    ];
  };
  # Endpoints and writable state are supplied at launch; they are not
  # embedded in the boot bundle.
  bootArtifacts =
    let
      pkgs = sys.pkgs;
      cfg = sys.config;
      kernel = cfg.boot.kernelPackages.kernel;
      # A read-only Nix state directory registering the system closure. Nix
      # records logical store paths, so the store it is loaded against is empty.
      lowerStoreState =
        pkgs.runCommand "supervm-lower-store-state" { nativeBuildInputs = [ cfg.nix.package ]; }
          ''
            export HOME="$TMPDIR"
            nix-store --store "local?real=$TMPDIR/store&state=$out&log=$TMPDIR/log" --load-db \
              < ${pkgs.closureInfo { rootPaths = [ cfg.system.build.toplevel ]; }}/registration
            # Runtime files that a read-only store never opens.
            rm -f "$out"/db/reserved "$out"/db/big-lock "$out"/db/db.sqlite-wal "$out"/db/db.sqlite-shm
          '';
      bundled = cfg.supervm.lowerStoreMetadata == "bundle";
      kernelParams =
        cfg.boot.kernelParams
        ++ [ "init=${cfg.system.build.toplevel}/init" ]
        ++ lib.optional bundled "supervm.lower_state=${lowerStoreState}";
      linuxTarget = pkgs.linux.target or pkgs.stdenv.hostPlatform.linux-kernel.target;
      image = if isArm64 then "${kernel.out}/${linuxTarget}" else "${kernel.dev}/vmlinux";
      cmdline = pkgs.writeText "supervm-kernel-cmdline" (
        "console=ttyS0 reboot=k panic=1 ${toString kernelParams}\n"
      );

      bootDescriptor = {
        version = 1;
        architecture = system;
        daxMode = cfg.supervm.dax.mode;
        # Requirements of this boot profile, not a native-validation claim.
        requiredHostPageBytes = 4096;
        guestPageBytes = 4096;
        daxAllocationBytes = if cfg.supervm.dax.mode == "never" then null else 65536;
        virtiofsTag = cfg.supervm.lowerTag;
        inherit (cfg.supervm) lowerStoreMetadata;
        inherit kernelParams;
        sealing = "guest-report-text-v1";
        storeOnDisk = false;
        volumes = [
          {
            mountPoint = cfg.supervm.dataDir;
            fsType = "ext4";
            serial = null;
            readOnly = false;
            direct = false;
            initialSizeMiB = cfg.supervm.stateVolumeMiB;
          }
        ];
      };
      manifest = pkgs.writeText "supervm-boot.json" (builtins.toJSON bootDescriptor);
    in
    pkgs.runCommand "supervm-boot-artifacts"
      {
        passthru = {
          inherit bootDescriptor;
          configuration = sys;
        };
      }
      ''
        mkdir -p "$out"
        ln -s ${lib.escapeShellArg image} "$out/kernel"
        ln -s ${lib.escapeShellArg baseInitrd} "$out/base-initrd"
        ln -s ${lib.escapeShellArg cfg.system.build.toplevel} "$out/system"
        ln -s ${manifest} "$out/boot.json"
        ln -s ${cmdline} "$out/cmdline"
        ${lib.optionalString bundled ''ln -s ${lowerStoreState} "$out/lower-store-state"''}
      '';

in

lib.throwIfNot (builtins.elem daxMode [
  "never"
  "inode"
  "always"
]) "supervm: daxMode must be one of never, inode, or always; got '${daxMode}'" bootArtifacts
