# Composes the guest's /nix/store as Nix's local-overlay store, with the lower
# layer served by Snix.
#
# The lower store reaches the guest by two different routes, because they carry
# different things:
#
#   file contents  -> virtio-fs, served by `snix store virtiofs`
#   path metadata  -> the Nix daemon protocol, served by `snix supervm metadata`
#
# Both are backed by the same castore, which is what makes them describe one
# immutable store rather than two that happen to agree.
#
# By default the metadata comes from the host (`lowerStoreMetadata = "host"`).
# That route needs a transport rather than a share: a unix socket cannot be
# reached across virtio-fs, since `connect()` resolves the path to an inode and
# the guest kernel has no listener bound to the host's inode. Nix speaks
# `unix://` and the host listens on vsock, so the guest relays one to the other.
# Every guest dials the same address, host CID 2 and one fixed port. Which
# guests a host listener serves, and what it tells them, is the host's concern.
#
# Alternatively the metadata comes with the files (`lowerStoreMetadata =
# "bundle"`): a Nix database built alongside the system, read in place from
# the lower store. Nothing on the host answers queries for such a guest.

{
  config,
  lib,
  pkgs,
  utils,
  ...
}:

let
  cfg = config.supervm;
  upperDir = "${cfg.dataDir}/upper-store";
  workDir = "${cfg.dataDir}/work";
  stateDir = "${cfg.dataDir}/nix-state";
  logDir = "${cfg.dataDir}/log";
  fromHost = cfg.lowerStoreMetadata == "host";
  # A stable name for the database, whose store path only the boot bundle knows.
  lowerState = "/run/supervm-lower-state";
  lowerStore =
    if fromHost then
      "unix://${cfg.lowerStoreDaemonSocket}"
    else
      # Nix makes sure a store directory has `.links` even when read-only, so
      # this store is addressed through the merged mount, where that exists.
      "local?state=${lowerState}&read-only=true";
  # The database describes the system that contains this unit, so the system
  # cannot name it. The boot bundle passes its path on the kernel command line.
  linkLowerState = pkgs.writeShellScript "supervm-link-lower-state" ''
    for word in $(< /proc/cmdline); do
      case $word in
        supervm.lower_state=/nix/store/*) exec ${pkgs.coreutils}/bin/ln -sfn "''${word#*=}" ${lowerState} ;;
      esac
    done
    echo "supervm.lower_state= is missing from the kernel command line" >&2
    exit 1
  '';
  overlayUri =
    "local-overlay://?"
    + lib.concatStringsSep "&" (
      lib.mapAttrsToList (key: value: "${key}=${lib.escapeURL value}") {
        lower-store = lowerStore;
        upper-layer = upperDir;
        state = stateDir;
        log = logDir;
        check-mount = "false";
      }
    );
in
{
  options.supervm = with lib; {
    enable = mkEnableOption "a /nix/store composed from a Snix lower store";

    stateVolumeMiB = mkOption {
      type = types.ints.positive;
      default = 4096;
      description = "Capacity in MiB when creating a new private state image. Existing images are not resized.";
    };

    dataDir = mkOption {
      type = types.path;
      default = "/data";
      description = ''
        Mount point of this VM's private state volume, holding the overlay's
        upper and work directories along with the Nix database and logs.

        Deliberately outside `/nix`, which is left holding nothing but the
        merged store the guest is meant to use. This is one VM's own disk,
        which happens to supply the overlay's upper layer; the lower store
        lives under `/lower-store`. Each of the three is private, shared, or
        merged, and having one place each makes which is which visible.

        This must be a real filesystem on a volume: OverlayFS requires an upper
        layer supporting `trusted.*`/`user.*` xattrs and valid `d_type`, which
        virtio-fs does not provide.
      '';
    };

    lowerTag = mkOption {
      type = types.str;
      default = "nix-lower";
      description = "virtio-fs tag for the lower store's contents.";
    };

    lowerDir = mkOption {
      type = types.path;
      default = "/lower-store/store";
      description = ''
        Where the lower store's contents are mounted in the guest.

        Kept beside {option}`lowerStoreDaemonSocket` under `/lower-store`, so the two
        routes to one store - its files and its metadata - sit together rather
        than in unrelated parts of the filesystem.
      '';
    };

    lowerStoreDaemonSocket = mkOption {
      type = types.path;
      default = "/lower-store/socket";
      description = ''
        Guest-side unix socket relayed to the host's Snix metadata endpoint,
        used as the local-overlay store's `lower-store`.
      '';
    };

    lowerStoreMetadata = mkOption {
      type = types.enum [
        "host"
        "bundle"
      ];
      default = "host";
      description = ''
        Where Nix learns which paths the lower store holds.

        `host` asks the host's Snix metadata endpoint over vsock. The answer is
        live and covers whatever that endpoint serves.

        `bundle` reads a Nix database built with the boot bundle, which names
        exactly this system's closure. Such a guest needs no host metadata
        endpoint and no vsock device. The bundle passes the database's store
        path as `supervm.lower_state=` on the kernel command line, and the host
        must serve that path among the guest's files.
      '';
    };

    metadataPort = mkOption {
      type = types.port;
      default = 5000;
      description = ''
        vsock port on the host (CID 2) where Snix answers Nix store queries.
        It must match the port `snix supervm metadata` listens on. Used when
        {option}`lowerStoreMetadata` is `host`.
      '';
    };

    dax.mode = mkOption {
      type = types.enum [
        "never"
        "inode"
        "always"
      ];
      default = "inode";
      description = ''
        Lower-store DAX mode. `never` uses ordinary virtio-fs reads,
        `inode` maps files selected by Snix policy, and `always` opts in
        all regular files. Active modes require a DAX-capable guest kernel.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    boot.initrd.systemd.enable = true;

    assertions = [
      {
        assertion = cfg.lowerDir != "/nix/store" && cfg.lowerDir != cfg.dataDir;
        message = "SuperVM lower, upper and merged stores require distinct mount points.";
      }
      {
        assertion = !config.nix.optimise.automatic && !config.nix.settings.auto-optimise-store;
        message = "Nix store optimisation is incompatible with the SuperVM overlay.";
      }
    ];

    fileSystems = {
      "/" = lib.mkDefault {
        device = "rootfs";
        fsType = "tmpfs";
        options = [
          "size=50%"
          "mode=0755"
        ];
        neededForBoot = true;
      };

      # The direct-boot contract attaches one private state disk first.
      "${cfg.dataDir}" = {
        device = "/dev/vda";
        fsType = "ext4";
        neededForBoot = true;
      };

      "${cfg.lowerDir}" = {
        device = cfg.lowerTag;
        fsType = "virtiofs";
        options = [
          "ro"
          "dax=${cfg.dax.mode}"
        ];
        neededForBoot = true;
      };

      "/nix/store" = {
        neededForBoot = true;
        overlay = {
          lowerdir = [ cfg.lowerDir ];
          upperdir = upperDir;
          workdir = workDir;
        };
      };
    };

    # Only the daemon opens the authoritative local overlay. Clients talk to
    # it over the ordinary Nix socket instead of opening the database directly.
    nix.settings.extra-experimental-features = [
      "local-overlay-store"
    ]
    ++ lib.optional (!fromHost) "read-only-local-store";
    environment.variables.NIX_REMOTE = "daemon";
    systemd.sockets.nix-daemon.enable = lib.mkDefault true;
    systemd.services.nix-daemon = {
      after = lib.mkIf fromHost [ "supervm-lower-store.socket" ];
      requires = lib.mkIf fromHost [ "supervm-lower-store.socket" ];
      enable = lib.mkDefault true;
      serviceConfig.ExecStartPre = lib.mkIf (!fromHost) [ linkLowerState ];
      serviceConfig.ExecStart = lib.mkForce [
        ""
        (utils.escapeSystemdExecArgs [
          "@${config.nix.package}/bin/nix-daemon"
          "nix-daemon"
          "--daemon"
          "--store"
          overlayUri
        ])
      ];
    };

    # The guest end of the metadata transport. Nix speaks `unix://`, so the
    # vsock connection is presented as a socket at the expected path.
    #
    # systemd holds the listening socket and starts one proxy per accepted
    # connection, which exits with it. The Nix daemon is itself socket-
    # activated, so an idle guest runs no proxy at all; a resident forwarder
    # would be a few MiB per VM spent waiting for a client that may never come.
    systemd.sockets.supervm-lower-store = lib.mkIf fromHost {
      description = "Socket for the Snix lower store";
      wantedBy = [ "sockets.target" ];
      socketConfig = {
        ListenStream = cfg.lowerStoreDaemonSocket;
        Accept = true;
        MaxConnections = 64;
        SocketMode = "0666";
        DirectoryMode = "0755";
      };
    };

    systemd.services."supervm-lower-store@" = lib.mkIf fromHost {
      description = "Relay to the Snix lower store";
      serviceConfig = {
        ExecStart = lib.escapeShellArgs [
          (lib.getExe pkgs.socat)
          "STDIO"
          "VSOCK-CONNECT:2:${toString cfg.metadataPort}"
        ];
        StandardInput = "socket";
        StandardOutput = "socket";
        StandardError = "journal";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        CapabilityBoundingSet = "";
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_VSOCK"
        ];
      };
    };

    # Nix must not be told to garbage collect or optimise a store whose lower
    # layer it does not own.
    nix.optimise.automatic = false;
    nix.settings.auto-optimise-store = false;
  };
}
