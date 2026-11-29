# Build direct-boot inputs from an evaluated NixOS configuration.

{
  lib,
  overlayStoreModule,
  guestKernelFor,
}:

{
  configuration,
  daxMode ? "inode",
}:

let
  system = sys.pkgs.stdenv.hostPlatform.system;
  isArm64 = system == "aarch64-linux";
  baseInitrd = "${sys.config.system.build.initialRamdisk}/${sys.config.system.boot.loader.initrdFile}";

  sys = configuration.extendModules {
    modules = [
      overlayStoreModule
      (import ./module.nix {
        inherit daxMode;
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
      kernelParams = cfg.boot.kernelParams ++ [ "init=${cfg.system.build.toplevel}/init" ];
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
    pkgs.runCommand "supervm-boot-artifacts" { passthru = { inherit bootDescriptor; }; } ''
      mkdir -p "$out"
      ln -s ${lib.escapeShellArg image} "$out/kernel"
      ln -s ${lib.escapeShellArg baseInitrd} "$out/base-initrd"
      ln -s ${lib.escapeShellArg cfg.system.build.toplevel} "$out/system"
      ln -s ${manifest} "$out/boot.json"
      ln -s ${cmdline} "$out/cmdline"
    '';

in

lib.throwIfNot (builtins.elem daxMode [
  "never"
  "inode"
  "always"
]) "supervm: daxMode must be one of never, inode, or always; got '${daxMode}'" bootArtifacts
