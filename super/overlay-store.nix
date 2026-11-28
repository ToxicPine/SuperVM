# Composes the guest's /nix/store as Nix's local-overlay store, with the lower
# layer served by Snix.
#
# The lower store reaches the guest by two different routes, because they carry
# different things:
#
#   file contents  -> virtio-fs, served by `snix store virtiofs`
#   path metadata  -> the Nix daemon protocol, served by `snix nix-daemon`
#
# Both are backed by the same castore, which is what makes them describe one
# immutable store rather than two that happen to agree.
#
# The metadata route needs a transport rather than a share: a unix socket
# cannot be reached across virtio-fs, since `connect()` resolves the path to an
# inode and the guest kernel has no listener bound to the host's inode. We
# bridge it over vsock instead.

{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.supervm;
  metadataCredential = "/run/supervm-private/metadata";
in
{
  options.supervm = with lib; {
    enable = mkEnableOption "a /nix/store composed from a Snix lower store";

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

    lowerStoreFsSocket = mkOption {
      type = types.str;
      description = ''
        Host-side vhost-user socket serving the lower store's contents.

        Whoever runs that server owns its lifetime; microvm.nix only connects
        to the socket. For SuperVM that is the `supervm` wrapper, because the
        castore and DAX cache behind it are shared between VMs and outlive any
        one of them.

        Distinct from {option}`lowerStoreDaemonSocket`, which is inside the guest and
        carries metadata rather than contents.
      '';
    };

    lowerStoreDaemonSocket = mkOption {
      type = types.path;
      default = "/lower-store/socket";
      description = ''
        Guest-side unix socket proxying to the shared Snix Nix daemon, used as
        the local-overlay store's `lower-store`.
      '';
    };

    dax = {
      mode = mkOption {
        type = types.enum [
          "never"
          "inode"
          "always"
        ];
        default = "inode";
        description = ''
          DAX policy for the lower store. `never` uses ordinary virtio-fs
          reads, `inode` maps only files selected by the Snix metadata policy,
          and `always` maps every regular file.

          The active modes require a guest kernel with `CONFIG_FUSE_DAX`,
          which stock nixpkgs kernels do not provide.
        '';
      };

      window = mkOption {
        type = with types; nullOr ints.positive;
        default = 8 * 1024 * 1024 * 1024;
        description = ''
          Size of the DAX window, for hypervisors that expect the VMM to pick
          one. Leave null for those that ask the server instead; see
          {option}`microvm.shares.*.dax.window`.
        '';
      };
    };

  };

  config = lib.mkIf cfg.enable {
    boot.initrd.systemd = {
      enable = true;
      services.supervm-metadata-credential = {
        description = "Move SuperVM metadata credential to volatile storage";
        requiredBy = [ "initrd-switch-root.service" ];
        before = [ "initrd-switch-root.service" ];
        unitConfig.DefaultDependencies = false;
        serviceConfig.Type = "oneshot";
        script = ''
          set -eu
          umask 077
          test "$(${pkgs.coreutils}/bin/stat -c %s /supervm-private/metadata)" = 36
          ${pkgs.coreutils}/bin/install -d -m 0700 /run/supervm-private
          ${pkgs.coreutils}/bin/install -m 0400 /supervm-private/metadata ${metadataCredential}
          ${pkgs.coreutils}/bin/rm /supervm-private/metadata
        '';
      };
    };

    microvm.shares = [
      {
        proto = "virtiofs";
        tag = cfg.lowerTag;
        mountPoint = cfg.lowerDir;
        readOnly = true;
        server.socket = cfg.lowerStoreFsSocket;
        inherit (cfg) dax;
      }
    ];

    microvm.storeOverlay = {
      inherit (cfg) lowerDir;
      upperDir = "${cfg.dataDir}/upper-store";
      workDir = "${cfg.dataDir}/work";
      stateDir = "${cfg.dataDir}/nix-state";
      logDir = "${cfg.dataDir}/log";
      lowerStore = "unix://${cfg.lowerStoreDaemonSocket}";

      # Nix cannot recognise this as an overlay of two local stores: the lower
      # layer is a virtio-fs mount whose metadata lives behind a daemon.
      checkMount = false;
    };

    # The guest end of the metadata transport. Nix speaks `unix://`, so the
    # vsock connection is presented as a socket at the expected path.
    #
    # systemd holds the listening socket and starts one proxy per accepted
    # connection, which exits with it. The Nix daemon is itself socket-
    # activated, so an idle guest runs no proxy at all; a resident forwarder
    # would be a few MiB per VM spent waiting for a client that may never come.
    systemd.sockets.supervm-lower-store = {
      description = "Socket for the scoped Snix lower store";
      wantedBy = [ "sockets.target" ];
      socketConfig = {
        ListenStream = cfg.lowerStoreDaemonSocket;
        Accept = true;
        MaxConnections = 64;
        SocketMode = "0666";
        DirectoryMode = "0755";
      };
    };

    systemd.services."supervm-lower-store@" = {
      description = "Relay to the scoped Snix lower store";
      serviceConfig = {
        ExecStart = lib.escapeShellArgs [
          (lib.getExe pkgs.python3)
          "${./boot/metadata-relay.py}"
          metadataCredential
        ];
        StandardInput = "socket";
        StandardOutput = "socket";
        StandardError = "journal";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        CapabilityBoundingSet = "";
        RestrictAddressFamilies = [ "AF_UNIX" "AF_VSOCK" ];
      };
    };

    # The daemon opens the lower store when it starts, so the socket must be
    # listening first. Both are sockets.target units, so no cycle is involved.
    systemd.services.nix-daemon = {
      after = [ "supervm-lower-store.socket" ];
      requires = [ "supervm-lower-store.socket" ];
    };

    # Nix must not be told to garbage collect or optimise a store whose lower
    # layer it does not own.
    nix.optimise.automatic = false;
    nix.settings.auto-optimise-store = false;
  };
}
