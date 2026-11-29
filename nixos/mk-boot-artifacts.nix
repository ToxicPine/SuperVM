# Build direct-boot inputs from a NixOS guest profile, without a launcher.

{
  lib,
  overlayStoreModule,
  defaultGuestConfigurationFor,
  guestKernelFor,
}:

{
  # Whether DAX is disabled, selected per inode, or forced for every file.
  daxMode ? "inode",

  system ? "x86_64-linux",

  # A null profile selects the built-in minimal guest for this system.
  profile ? null,
}:

let
  guestConfiguration =
    if profile == null then defaultGuestConfigurationFor system else import ./guest-profile.nix profile;

  isArm64 = system == "aarch64-linux";
  baseInitrd = "${sys.config.system.build.initialRamdisk}/${sys.config.system.boot.loader.initrdFile}";

  sys = guestConfiguration.extendModules {
    modules = [
      overlayStoreModule
      (import ./template.nix {
        inherit daxMode;
        guestKernel = guestKernelFor system;
      })
      ({ config, pkgs, ... }: {
        assertions = [
          {
            assertion = pkgs.stdenv.hostPlatform.system == system;
            message = "SuperVM guest profile architecture must match the requested boot bundle";
          }
        ];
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
      ranges = pkgs.callPackage ./kernel-image-ranges { guestKernel = kernel; };
      image = if isArm64 then "${kernel.out}/${linuxTarget}" else "${ranges}/kernel-image";
      cmdline = pkgs.writeText "supervm-kernel-cmdline" (
        "console=ttyS0 reboot=k panic=1 ${toString kernelParams}\n"
      );

      bootDescriptor = {
        version = 1;
        architecture = system;
        daxMode = cfg.supervm.dax.mode;
        # Requirements of this boot profile, not a native-validation claim.
        requiredHostPageBytes = if isArm64 && cfg.supervm.dax.mode == "never" then null else 4096;
        guestPageBytes = 4096;
        daxAllocationBytes = if cfg.supervm.dax.mode == "never" then null else 65536;
        virtiofsTag = cfg.supervm.lowerTag;
        inherit kernelParams;
        sealing = if isArm64 then "none" else "x86-precomputed-ranges";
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
    assert pkgs.stdenv.hostPlatform.system == system;
    pkgs.runCommand "supervm-boot-artifacts" { passthru = { inherit bootDescriptor; }; } (
      ''
        mkdir -p "$out"
        ln -s ${lib.escapeShellArg image} "$out/kernel"
        ln -s ${lib.escapeShellArg baseInitrd} "$out/base-initrd"
        ln -s ${lib.escapeShellArg cfg.system.build.toplevel} "$out/system"
        ln -s ${manifest} "$out/boot.json"
        ln -s ${cmdline} "$out/cmdline"

      ''
      + lib.optionalString (!isArm64) ''
        ln -s ${ranges}/ranges.json "$out/ranges.json"
      ''
    );

in

lib.throwIfNot (builtins.elem daxMode [
  "never"
  "inode"
  "always"
]) "supervm: daxMode must be one of never, inode, or always; got '${daxMode}'" bootArtifacts
