{ config, lib, ... }:
{
  options.services.supervm.sharedCidPool = lib.mkEnableOption ''
    the host-wide SuperVM vsock CID reservation pool
  '';

  config = lib.mkIf config.services.supervm.sharedCidPool {
    # Stable root-owned files: launch accounts can flock them but cannot
    # unlink or replace the inode while other launchers hold reservations.
    systemd.tmpfiles.rules = [
      "d /run/supervm-cids 0755 root root -"
    ]
    ++ builtins.genList (i: "f /run/supervm-cids/${toString (1024 + i)} 0444 root root -") 256;
  };
}
