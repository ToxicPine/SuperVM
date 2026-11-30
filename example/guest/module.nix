# Direct boot uses the selected kernel and NixOS's own initrd.
{
  guestKernel,
  daxMode,
  lowerStoreMetadata,
}:

{ lib, pkgs, ... }:

{
  imports = [ ./free-initramfs.nix ];

  supervm = {
    enable = true;
    dax.mode = daxMode;
    inherit lowerStoreMetadata;
  };

  boot = {
    loader.grub.enable = lib.mkDefault false;
    kernelPackages = lib.mkForce (pkgs.linuxPackagesFor guestKernel);
    # Use the kernel configured for the VMM boot handshake.
    kernelPatches = lib.mkForce [ ];
    kernel.features = lib.mkForce { };
    kernel.randstructSeed = lib.mkForce "";

    # Load the block driver from the initrd after the seal. Probing it earlier
    # can wait for partition I/O while the VMM is still deferring queues.
    initrd.includeDefaultModules = lib.mkDefault false;
    initrd.kernelModules = [ "virtio_blk" ];
    initrd.systemd.tpm2.enable = lib.mkDefault false;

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

  documentation.enable = lib.mkDefault false;
  networking.useNetworkd = lib.mkDefault true;
  systemd.network.wait-online.enable = lib.mkDefault false;
}
