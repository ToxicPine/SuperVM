{
  description = "Fleet memory benchmark for SuperVM guests.";

  inputs = {
    supervm.url = "path:..";
    nixpkgs.follows = "supervm/nixpkgs";
  };

  outputs =
    {
      self,
      supervm,
      nixpkgs,
    }:
    let
      inherit (nixpkgs) lib;
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forSystems = lib.genAttrs systems;

      metadataPort = 5731;

      mkBootArtifacts = import (supervm + "/example/guest/build.nix") {
        inherit lib;
        inherit (supervm.lib.supervm) guestKernelFor;
        overlayStoreModule = supervm.nixosModules.overlayStore;
      };
      mkStockBundle = import ./stock.nix {
        inherit lib;
        inherit (supervm.lib.supervm) guestKernelFor;
        freeInitramfsModule = supervm + "/example/guest/free-initramfs.nix";
      };
      # crosvm at the revision SuperVM patches, without the patches.
      stockCrosvm =
        system:
        supervm.packages.${system}.vmm.overrideAttrs (old: {
          pname = "crosvm-stock";
          patches = lib.subtractLists old.passthru.supervmPatches old.patches;
        });
      guest =
        system: modules:
        lib.nixosSystem {
          inherit system;
          modules = [ ./guest.nix ] ++ modules;
        };
      supervmGuest = system: guest system [ { supervm.metadataPort = metadataPort; } ];

      # One bundle per benchmark family. See `FAMILIES` in bench.py.
      bundles = forSystems (system: {
        shared = mkBootArtifacts {
          configuration = supervmGuest system;
          daxMode = "always";
        };
        isolated = mkBootArtifacts {
          configuration = supervmGuest system;
          daxMode = "always";
          lowerStoreMetadata = "bundle";
        };
        unshared = mkBootArtifacts {
          configuration = supervmGuest system;
          daxMode = "never";
        };
        stock = mkStockBundle { configuration = guest system [ ]; };
      });

      runner =
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          components = supervm.packages.${system};
          bundle = bundles.${system};
        in
        pkgs.writeShellApplication {
          name = "supervm-bench";
          # `nix` and `systemd-run` come from the host.
          runtimeInputs = [
            pkgs.python3
            pkgs.e2fsprogs
          ];
          text = ''
            # The benchmark measures the cgroup it runs in, so give it one of its own.
            exec systemd-run --user --scope --quiet --collect -p Delegate=yes -- \
              python3 ${./bench.py} \
              --modified-crosvm ${components.vmm}/bin/crosvm \
              --snix ${components.snix}/bin/snix \
              --bundle shared=${bundle.shared} \
              --bundle isolated=${bundle.isolated} \
              --bundle unshared=${bundle.unshared} \
              --stock-crosvm ${stockCrosvm system}/bin/crosvm \
              --bundle stock=${bundle.stock} \
              --metadata-port ${toString metadataPort} \
              "$@"
          '';
        };

      chart =
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        pkgs.writeShellApplication {
          name = "supervm-bench-chart";
          runtimeInputs = [ (pkgs.python3.withPackages (python: [ python.matplotlib ])) ];
          text = ''exec python3 ${./chart.py} "$@"'';
        };
    in
    {
      packages = forSystems (
        system:
        bundles.${system}
        // {
          default = runner system;
          chart = chart system;
        }
      );

      apps = forSystems (system: {
        default = {
          type = "app";
          program = lib.getExe self.packages.${system}.default;
          meta.description = "Measure host memory for a fixed number of idle guests";
        };
        chart = {
          type = "app";
          program = lib.getExe self.packages.${system}.chart;
          meta.description = "Chart the totals of several benchmark results";
        };
      });
    };
}
