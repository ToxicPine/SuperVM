{
  description = "Example SuperVM host configuration and NixOS guest.";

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
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forSystems = nixpkgs.lib.genAttrs systems;
      mkBootArtifacts = import ./guest/build.nix {
        inherit (nixpkgs) lib;
        inherit (supervm.lib.supervm) guestKernelFor;
        overlayStoreModule = supervm.nixosModules.overlayStore;
      };
      guests = forSystems (
        system:
        mkBootArtifacts {
          configuration = import ./guest/configuration.nix { inherit nixpkgs system; };
          daxMode = "always";
        }
      );
    in
    {
      nixosConfigurations = nixpkgs.lib.mapAttrs (_: bundle: bundle.configuration) guests;

      packages = forSystems (system: {
        default = guests.${system};
        # The same guest, given only its own closure and no host metadata endpoint.
        isolated = mkBootArtifacts {
          configuration = import ./guest/configuration.nix { inherit nixpkgs system; };
          daxMode = "always";
          lowerStoreMetadata = "bundle";
        };
      });

      checks = forSystems (system: {
        host-configuration = import ./host/checks.nix {
          flake = self;
          pkgs = nixpkgs.legacyPackages.${system};
          inherit system;
        };
        boot-artifacts = import ./guest/checks.nix {
          flake = self;
          pkgs = nixpkgs.legacyPackages.${system};
          inherit system;
        };
      });

      nixosModules.host = import ./host { inherit supervm; };

      lib = { inherit mkBootArtifacts; };
    };
}
