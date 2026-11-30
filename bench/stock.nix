# The baseline: the benchmark guest as stock crosvm would run it, with nothing
# shared between guests. It has the same NixOS system, guest kernel and boot
# parameters as the SuperVM families, and reads its store from a read-only disk
# image of its own closure, as mainline microvm.nix arranges it.

{
  lib,
  guestKernelFor,
  freeInitramfsModule,
}:

{ configuration }:

let
  system = configuration.pkgs.stdenv.hostPlatform.system;
  guestKernel = guestKernelFor system;

  sys = configuration.extendModules {
    modules = [
      # A guest-side saving that owes nothing to SuperVM's host side.
      freeInitramfsModule
      (
        { lib, pkgs, ... }:
        {
          boot = {
            loader.grub.enable = lib.mkDefault false;
            kernelPackages = lib.mkForce (pkgs.linuxPackagesFor guestKernel);
            kernelPatches = lib.mkForce [ ];
            kernel.features = lib.mkForce { };
            kernel.randstructSeed = lib.mkForce "";

            initrd.systemd.enable = true;
            initrd.includeDefaultModules = lib.mkDefault false;
            initrd.kernelModules = [
              "virtio_blk"
              "erofs"
            ];
            initrd.systemd.tpm2.enable = lib.mkDefault false;

            # As example/guest/module.nix sets them for a SuperVM guest.
            kernelParams = [
              "8250.nr_uarts=1"
              "page_reporting.page_reporting_order=0"
            ];
            blacklistedKernelModules = [
              "cfg80211"
              "rfkill"
              "intel_pstate"
              "drm"
            ];
          };

          fileSystems = {
            "/" = {
              device = "rootfs";
              fsType = "tmpfs";
              options = [
                "size=50%"
                "mode=0755"
              ];
              neededForBoot = true;
            };
            "/nix/store" = {
              device = "/dev/vda";
              fsType = "erofs";
              options = [ "ro" ];
              neededForBoot = true;
            };
          };

          documentation.enable = lib.mkDefault false;
          networking.useNetworkd = lib.mkDefault true;
          systemd.network.wait-online.enable = lib.mkDefault false;
        }
      )
    ];
  };

  pkgs = sys.pkgs;
  cfg = sys.config;
  toplevel = cfg.system.build.toplevel;
  kernel = cfg.boot.kernelPackages.kernel;
  linuxTarget = pkgs.linux.target or pkgs.stdenv.hostPlatform.linux-kernel.target;
  image =
    if system == "aarch64-linux" then "${kernel.out}/${linuxTarget}" else "${kernel.dev}/vmlinux";

  storeImage =
    pkgs.runCommand "supervm-bench-stock-store.erofs" { nativeBuildInputs = [ pkgs.erofs-utils ]; }
      ''
        mkdir store
        xargs cp -a -t store < ${pkgs.closureInfo { rootPaths = [ toplevel ]; }}/store-paths
        mkfs.erofs -T 0 --all-root "$out" store
      '';

  cmdline = pkgs.writeText "supervm-bench-stock-cmdline" (
    "console=ttyS0 reboot=k panic=1 ${toString cfg.boot.kernelParams} init=${toplevel}/init\n"
  );
in
pkgs.runCommand "supervm-bench-stock-bundle" { } ''
  mkdir -p "$out"
  ln -s ${lib.escapeShellArg image} "$out/kernel"
  ln -s ${cfg.system.build.initialRamdisk}/${cfg.system.boot.loader.initrdFile} "$out/base-initrd"
  ln -s ${toplevel} "$out/system"
  ln -s ${cmdline} "$out/cmdline"
  ln -s ${storeImage} "$out/store.img"
''
