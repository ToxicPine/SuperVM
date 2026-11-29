# Turn a guest profile into a runnable SuperVM.
#
# `extendModules` layers the template over the caller's configuration without
# the original having to anticipate it, so a caller brings a plain NixOS config
# and keeps their own settings.

{
  lib,
  templateModules,
  defaultGuestConfigurationFor,
  guestKernelFor,
  vmPackagesModule,
}:

{
  # Host directory holding this VM's upper store.
  upperStoreDir,

  # Host-side socket the wrapper serves this VM's lower-store contents on.
  lowerStoreFsSocket,

  # Whether DAX is disabled, selected per inode, or forced for every file.
  daxMode ? "inode",

  system ? "x86_64-linux",

  # A null profile selects the built-in minimal guest for this system.
  profile ? null,

  bootArtifactsOnly ? false,
}:

let
  guestConfiguration =
    if profile == null then
      defaultGuestConfigurationFor system
    else
      import ../lib/guest-profile.nix profile;

  # `upperStoreDir` is host-side state owned by this API, not a NixOS option.
  # Reject a relative path here, before it is interpolated into microvm.volumes
  # and microvm.nix silently resolves it relative to its own state directory.
  upperStoreDirIsAbsolute = builtins.isString upperStoreDir && lib.hasPrefix "/" upperStoreDir;
  upperStoreDirDescription =
    if builtins.isString upperStoreDir then
      "'${upperStoreDir}'"
    else
      "a ${builtins.typeOf upperStoreDir}";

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
        microvm.initrdPath = "/proc/self/fd/5";
      })
    ]
    ++ templateModules {
      inherit
        daxMode
        upperStoreDir
        lowerStoreFsSocket
        ;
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
        guestPageBytes = if arm64BootOnly then null else 4096;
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

lib.throwIfNot upperStoreDirIsAbsolute
  "supervm: upperStoreDir must be an absolute path string, got ${upperStoreDirDescription}"
  (
    lib.throwIfNot
      (builtins.elem daxMode [
        "never"
        "inode"
        "always"
      ])
      "supervm: daxMode must be one of never, inode, or always; got '${daxMode}'"
      (
        lib.throwIf (arm64BootOnly && daxMode != "never")
          "supervm: ARM64 development boot requires explicit daxMode = \"never\"; sealing and DAX are not enabled"
          (
            if bootArtifactsOnly then
              bootArtifacts
            else
              sys.config.microvm.declaredRunner.overrideAttrs (old: {
                buildCommand = old.buildCommand + ''
                  printf '%s\n' ${lib.escapeShellArg sys.config.supervm.dax.mode} > "$out/share/microvm/dax-mode"
                  cp -L "$out/bin/microvm-run" "$out/bin/microvm-run.private"
                  chmod u+w "$out/bin/microvm-run.private"
                  mv -f "$out/bin/microvm-run.private" "$out/bin/microvm-run"
                  rm -f "$out/share/microvm/vsock-cid"
                  substituteInPlace "$out/bin/microvm-run" --replace-fail '--vsock 2147483647' '--vsock "''${SUPERVM_INSTANCE_CID:?launch through supervm}"'
                  touch "$out/share/microvm/private-boot-v1"
                  printf '%s\n' ${lib.escapeShellArg system} > "$out/share/microvm/guest-system"
                  ln -s ${lib.escapeShellArg baseInitrd} "$out/share/microvm/base-initrd"
                '';
              })
          )
      )
  )
