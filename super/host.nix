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
    launcherPackage = lib.mkOption {
      type = lib.types.package;
      description = "SuperVM launcher used by managed VM units.";
    };
    guests = lib.mkOption {
      default = { };
      description = "Prepared guests available as manually started user services.";
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            stateDirectory = lib.mkOption {
              type = lib.types.strMatching "/.+";
              description = "Absolute path to an already prepared SuperVM state directory.";
            };
            memoryMaxMiB = lib.mkOption {
              type = lib.types.nullOr lib.types.ints.positive;
              default = null;
              description = "Maximum memory charged to the guest unit, in MiB (not guest RAM size).";
            };
            cpuQuotaPercent = lib.mkOption {
              type = lib.types.nullOr lib.types.ints.positive;
              default = null;
              description = "CPU quota as a percentage of one CPU, summed across the guest unit.";
            };
            tasksMax = lib.mkOption {
              type = lib.types.nullOr lib.types.ints.positive;
              default = null;
              description = "Maximum processes and threads in the guest unit.";
            };
          };
        }
      );
    };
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
    (lib.mkIf (cfg.guests != { }) {
      assertions = [
        {
          assertion = cfg.managedStore;
          message = "services.supervm.guests requires services.supervm.managedStore.";
        }
        {
          assertion = lib.all (name: builtins.match "[a-zA-Z0-9_-]+" name != null) (
            builtins.attrNames cfg.guests
          );
          message = "SuperVM guest names may contain only letters, digits, underscores, and hyphens.";
        }
      ];
      systemd.user.services = lib.mapAttrs' (
        name: guest:
        lib.nameValuePair "supervm-guest-${name}" {
          description = "SuperVM guest ${name}";
          after = [ "supervm-store.service" ];
          bindsTo = [ "supervm-store.service" ];
          environment.SUPERVM_STORE_MODE = "managed";
          script = ''
            exec ${cfg.launcherPackage}/bin/supervm launch -- ${lib.escapeShellArg guest.stateDirectory}
          '';
          serviceConfig = {
            Type = "exec";
            KillMode = "mixed";
            TimeoutStopSec = "45s";
            UMask = "0077";
            MemoryAccounting = true;
            CPUAccounting = true;
            IOAccounting = true;
            TasksAccounting = true;
          }
          // lib.optionalAttrs (guest.memoryMaxMiB != null) {
            MemoryMax = "${toString guest.memoryMaxMiB}M";
          }
          // lib.optionalAttrs (guest.cpuQuotaPercent != null) {
            CPUQuota = "${toString guest.cpuQuotaPercent}%";
          }
          // lib.optionalAttrs (guest.tasksMax != null) {
            TasksMax = guest.tasksMax;
          };
        }
      ) cfg.guests;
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
