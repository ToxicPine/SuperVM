{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.supervm;
  storeSocket = "grpc+unix:%t/supervm-store/store.sock";
in
{
  options.services.supervm = {
    sharedCidPool = lib.mkEnableOption "host-wide lock files for vsock CIDs, one per CID, for launchers to hold with flock(1)";
    managedStore = lib.mkEnableOption "per-user systemd services for the shared Snix store and its guest metadata endpoint";
    metadataPort = lib.mkOption {
      type = lib.types.port;
      default = 5000;
      description = ''
        Host vsock port where the managed metadata endpoint answers guest Nix
        store queries. Guests dial this port; see `supervm.metadataPort` in the
        guest module.
      '';
    };
    snixPackage = lib.mkOption {
      type = lib.types.package;
      description = "Snix package used by the managed services.";
    };
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.sharedCidPool {
      # A CID is host-wide, so the lock for it must be too. These files are
      # stable and root-owned: any launcher can flock one, and none can unlink
      # or replace the inode while another holds it.
      systemd.tmpfiles.rules = [
        "d /run/supervm-cids 0755 root root -"
      ]
      ++ builtins.genList (i: "f /run/supervm-cids/${toString (1024 + i)} 0444 root root -") 256;
    })
    (lib.mkIf cfg.managedStore {
      # The host end of guest vsock connections.
      boot.kernelModules = [ "vhost_vsock" ];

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

      # One listener answers every guest of this user. It is read-only and
      # serves the whole store, like the store files a guest is given by
      # `snix store virtiofs --whole-store`.
      systemd.user.services.supervm-metadata = {
        description = "SuperVM shared Nix metadata for guests";
        requires = [ "supervm-store.service" ];
        after = [ "supervm-store.service" ];
        environment = {
          BLOB_STORE_ADDR = storeSocket;
          CHUNK_STORE_ADDR = storeSocket;
          DIRECTORY_SERVICE_ADDR = storeSocket;
          PATH_INFO_SERVICE_ADDR = storeSocket;
        };
        serviceConfig = {
          ExecStart = "${cfg.snixPackage}/bin/snix supervm metadata -l vsock:2:${toString cfg.metadataPort} --whole-store";
          Restart = "on-failure";
        };
      };
    })
  ];
}
