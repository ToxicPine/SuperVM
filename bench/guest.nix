# The benchmark guest: NixOS with as little running as possible, so that a
# measurement reflects the platform and not a workload. Adapted from the
# minimal guest of the original benchmark.
{ lib, modulesPath, ... }:
{
  imports = [ "${modulesPath}/profiles/minimal.nix" ];

  networking.hostName = "bench";
  system.stateVersion = "24.05";

  # A quiet console. Boot status lines on the emulated serial port otherwise
  # dominate boot time, and the benchmark only waits for the login prompt.
  boot.kernelParams = [
    "quiet"
    "loglevel=3"
    "systemd.show_status=false"
  ];

  services = {
    journald = {
      storage = "volatile";
      extraConfig = ''
        RuntimeMaxUse=8M
        ForwardToConsole=no
      '';
    };
    nscd.enable = false;
    timesyncd.enable = false;
    udisks2.enable = false;
  };

  systemd.oomd.enable = false;
  system.nssModules = lib.mkForce [ ];

  nix = {
    channel.enable = false;
    gc.automatic = false;
  };

  security.sudo.enable = false;
  console.enable = false;
  programs.command-not-found.enable = false;

  environment = {
    defaultPackages = lib.mkForce [ ];
    systemPackages = [ ];
  };
}
