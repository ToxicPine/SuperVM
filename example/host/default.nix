{ supervm }:
{ pkgs, ... }:
{
  imports = [ supervm.nixosModules.host ];

  services.supervm = {
    managedStore = true;
    sharedCidPool = true;
  };

  environment.systemPackages = [
    supervm.packages.${pkgs.stdenv.hostPlatform.system}.vmm
    supervm.packages.${pkgs.stdenv.hostPlatform.system}.snix
    pkgs.jq
    pkgs.e2fsprogs
  ];
  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];

  users.users.vmrunner = {
    isNormalUser = true;
    description = "SuperVM example operator";
    extraGroups = [ "kvm" ];
    linger = true;
  };
  services.udev.extraRules = ''
    KERNEL=="vhost-vsock", GROUP="kvm", MODE="0660"
  '';
}
