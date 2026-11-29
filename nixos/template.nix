# Direct boot uses the selected kernel and NixOS's own initrd.
{ guestKernel, daxMode }:

{ lib, pkgs, ... }:

{
  supervm = {
    enable = true;
    dax.mode = daxMode;
  };

  boot = {
    loader.grub.enable = lib.mkDefault false;
    kernelPackages = lib.mkForce (pkgs.linuxPackagesFor guestKernel);
    # Keep the kernel and the range manifest paired after NixOS overrides.
    kernelPatches = lib.mkForce [ ];
    kernel.features = lib.mkForce { };
    kernel.randstructSeed = lib.mkForce "";

    # Storage drivers are built into the guest kernel. Guest profiles can
    # still add their own modules without pulling in the bare-metal defaults.
    initrd.includeDefaultModules = lib.mkDefault false;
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
