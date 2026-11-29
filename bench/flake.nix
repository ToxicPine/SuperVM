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
      guest =
        system:
        lib.nixosSystem {
          inherit system;
          modules = [
            ./guest.nix
            { supervm.metadataPort = metadataPort; }
          ];
        };

      # One bundle per benchmark family. See `FAMILIES` in bench.py.
      bundles = forSystems (system: {
        shared = mkBootArtifacts {
          configuration = guest system;
          daxMode = "always";
        };
        isolated = mkBootArtifacts {
          configuration = guest system;
          daxMode = "always";
          lowerStoreMetadata = "bundle";
        };
        unshared = mkBootArtifacts {
          configuration = guest system;
          daxMode = "never";
        };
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
              --crosvm ${components.vmm}/bin/crosvm \
              --snix ${components.snix}/bin/snix \
              --bundle shared=${bundle.shared} \
              --bundle isolated=${bundle.isolated} \
              --bundle unshared=${bundle.unshared} \
              --metadata-port ${toString metadataPort} \
              "$@"
          '';
        };
    in
    {
      packages = forSystems (system: bundles.${system} // { default = runner system; });

      apps = forSystems (system: {
        default = {
          type = "app";
          program = lib.getExe self.packages.${system}.default;
          meta.description = "Measure host memory for a fixed number of idle guests";
        };
      });
    };
}
