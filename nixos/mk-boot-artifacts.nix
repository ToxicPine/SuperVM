# Build direct-boot inputs from a NixOS guest profile, without a launcher.

{
  lib,
  templateModules,
  defaultGuestConfigurationFor,
  guestKernelFor,
  vmPackagesModule,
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
    if profile == null then
      defaultGuestConfigurationFor system
    else
      import ./guest-profile.nix profile;

  arm64BootOnly = system == "aarch64-linux";
  baseInitrd = "${sys.config.system.build.initialRamdisk}/${sys.config.system.boot.loader.initrdFile}";

  sys = guestConfiguration.extendModules {
    modules = [
      vmPackagesModule
      ({ config, pkgs, ... }: {
        assertions = [
          {
            assertion = pkgs.stdenv.hostPlatform.system == system;
            message = "SuperVM guest profile architecture must match the requested runner system";
          }
          {
            assertion = !arm64BootOnly || config.supervm.dax.mode == "never";
            message = "ARM64 development boot does not support DAX";
          }
        ];
      })
    ]
    ++ templateModules {
      inherit daxMode;
      guestKernel = guestKernelFor system;
    };
  };
  # Endpoints and writable state are supplied at launch; they are not
  # embedded in the boot bundle.
  bootArtifacts =
    let
      pkgs = sys.pkgs;
      cfg = sys.config;
      kernel = cfg.microvm.kernel;
      linuxTarget = pkgs.linux.target or pkgs.stdenv.hostPlatform.linux-kernel.target;
      ranges = pkgs.callPackage ./kernel-image-ranges { guestKernel = kernel; };
      image = if arm64BootOnly then "${kernel.out}/${linuxTarget}" else "${ranges}/kernel-image";
      cmdline = pkgs.writeText "supervm-kernel-cmdline" (
        "console=ttyS0 reboot=k panic=1 ${toString cfg.microvm.kernelParams}\n"
      );

      bootDescriptor = {
        version = 1;
        architecture = system;
        daxMode = cfg.supervm.dax.mode;
        # Requirements of this boot profile, not a native-validation claim.
        requiredHostPageBytes = if arm64BootOnly then null else 4096;
        guestPageBytes = 4096;
        daxAllocationBytes = if cfg.supervm.dax.mode == "never" then null else 65536;
        virtiofsTag = cfg.supervm.lowerTag;
        kernelParams = cfg.microvm.kernelParams;
        sealing = if arm64BootOnly then "none" else "x86-precomputed-ranges";
        storeOnDisk = cfg.microvm.storeOnDisk;
        # Preserve guest device order without exporting host image paths.
        volumes = map (
          volume: {
            inherit (volume)
              mountPoint
              fsType
              serial
              readOnly
              direct
              ;
            initialSizeMiB = volume.size;
          }
        ) cfg.microvm.volumes;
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
      + lib.optionalString (!arm64BootOnly) ''
        ln -s ${ranges}/ranges.json "$out/ranges.json"
      ''
    );

in

lib.throwIfNot
  (builtins.elem daxMode [ "never" "inode" "always" ])
  "supervm: daxMode must be one of never, inode, or always; got '${daxMode}'"
  (lib.throwIf (arm64BootOnly && daxMode != "never")
    "supervm: ARM64 development boot requires explicit daxMode = \"never\"; sealing and DAX are not enabled"
    bootArtifacts)
