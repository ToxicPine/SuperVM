{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.supervm;
in
{
  options.services.supervm = {
    sharedCidPool = lib.mkEnableOption "the host-wide SuperVM vsock CID reservation pool";
    managedStore = lib.mkEnableOption "a per-user systemd service for the shared Snix store";
    snixPackage = lib.mkOption {
      type = lib.types.package;
      description = "Snix package used by the managed shared store.";
    };
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.sharedCidPool {
      # Stable root-owned files: launch accounts can flock them but cannot
      # unlink or replace the inode while other launchers hold reservations.
      systemd.tmpfiles.rules = [
        "d /run/supervm-cids 0755 root root -"
      ]
      ++ builtins.genList (i: "f /run/supervm-cids/${toString (1024 + i)} 0444 root root -") 256;
    })
    (lib.mkIf cfg.managedStore {
      systemd.user.services.supervm-store = {
        description = "SuperVM private shared Snix store";
        serviceConfig = {
          RuntimeDirectory = "supervm-store";
          RuntimeDirectoryMode = "0700";
          UMask = "0077";
          ExecStartPre = "${pkgs.coreutils}/bin/mkdir -p \"%h/.local/state/supervm-v2/castore/blobs\" \"%h/.local/state/supervm-v2/castore/chunks\" \"%h/.local/state/supervm-v2/store\"";
          ExecStart = lib.concatStringsSep " " [
            "${cfg.snixPackage}/bin/snix store daemon"
            "-l \"%t/supervm-store/store.sock\" --unix-listen-unlink"
            "--blob-store-addr \"objectstore+file:%h/.local/state/supervm-v2/castore/blobs\""
            "--chunk-store-addr \"objectstore+file:%h/.local/state/supervm-v2/castore/chunks\""
            "--directory-service-addr \"redb:%h/.local/state/supervm-v2/castore/directories.redb\""
            "--path-info-service-addr \"redb:%h/.local/state/supervm-v2/store/pathinfo.redb\""
          ];
        };
      };
    })
  ];
}
