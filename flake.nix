{
  description = "crosvm and Snix components for memory-efficient NixOS guests.";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    snix.url = "path:./snix";
    snix.inputs.nixpkgs.follows = "nixpkgs";

    microvm-super.url = "github:ToxicPine/microvm.nix/supervm";
    microvm-super.inputs.nixpkgs.follows = "nixpkgs";

    crosvm-super.url = "path:./vmm";
    crosvm-super.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs =
    {
      self,
      nixpkgs,
      snix,
      microvm-super,
      crosvm-super,
    }:
    let
      systems = [
        "x86_64-linux"
      ];
      forAllSystems = nixpkgs.lib.genAttrs systems;

      defaultGuestConfigurationFor =
        system:
        import ./nixos/default-guest.nix {
          inherit nixpkgs system;
        };

      vmPackagesOverlay = _final: prev: {
        crosvm = crosvm-super.packages.${prev.stdenv.hostPlatform.system}.crosvm-super;
      };

      templateModules = import ./nixos/template.nix {
        overlayStoreModule = self.nixosModules.overlayStore;
        microvm = microvm-super;
      };


    in
    {
      packages = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          guestKernel = import ./nixos/guest-kernel.nix {
            inherit (pkgs) lib linux_latest;
          };
        in
        {
          inherit (snix.packages.${system}) snix;

          guest-boot-artifacts = self.lib.supervm.mkBootArtifacts { inherit system; };
          guest-boot-artifacts-no-dax = self.lib.supervm.mkBootArtifacts {
            inherit system;
            daxMode = "never";
          };



          # Imported rather than callPackage'd: callPackage would replace the
          # kernel's own `.override` with its own, and NixOS overrides kernels
          # with `features` while evaluating `microvm.kernel`.
          guest-kernel = guestKernel;

          inherit (crosvm-super.packages.${system}) crosvm-super;

          guest-kernel-image-ranges = pkgs.callPackage ./nixos/kernel-image-ranges {
            inherit guestKernel;
          };
        }
      );

      # The SuperVM-specific guest wiring: the overlay store's lower layer
      # served by Snix, and the transport carrying its metadata. This is policy
      # that deliberately does not belong in microvm.nix, whose equivalent
      # options stay generic.
      nixosModules.host =
        { lib, pkgs, ... }:
        {
          imports = [ ./nixos/host.nix ];
          services.supervm.snixPackage = lib.mkDefault snix.packages.${pkgs.stdenv.hostPlatform.system}.snix;
        };
      nixosModules.overlayStore = ./nixos/overlay-store.nix;

      overlays.default = vmPackagesOverlay;

      apps = forAllSystems (system: {
        vmm = {
          type = "app";
          program = "${self.packages.${system}.crosvm-super}/bin/crosvm";
          meta.description = "Run the crosvm-based VMM directly";
        };
        snix = {
          type = "app";
          program = "${self.packages.${system}.snix}/bin/snix";
          meta.description = "Run the Snix storage and guest-serving CLI directly";
        };
      });

      lib = {
        supervm.arm64DevelopmentKernel =
          import ./nixos/arm64-boot-kernel.nix {
            inherit (nixpkgs.legacyPackages.aarch64-linux) lib linux_latest;
          };

        supervm.x86SealFixtureInitrd =
          nixpkgs.legacyPackages.x86_64-linux.callPackage ./nixos/kernel-image-ranges/fixture-initrd.nix { };

        # Seal-only hardware fixture; not part of the default ARM64 boot bundle.
        supervm.arm64SealFixture =
          let
            pkgs = nixpkgs.legacyPackages.aarch64-linux;
          in
          pkgs.callPackage ./nixos/kernel-image-ranges/arm64-fixture.nix {
            guestKernel = self.lib.supervm.arm64DevelopmentKernel;
          };

        supervm.mkBootArtifacts = import ./nixos/mk-boot-artifacts.nix {
          inherit (nixpkgs) lib;
          inherit
            templateModules
            defaultGuestConfigurationFor
            ;
          guestKernelFor =
            system:
            if system == "aarch64-linux" then
              self.lib.supervm.arm64DevelopmentKernel
            else
              self.packages.${system}.guest-kernel;
          vmPackagesModule =
            { lib, ... }:
            {
              nixpkgs.overlays = lib.mkAfter [ vmPackagesOverlay ];
            };
        };
      };

      devShells = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          default = pkgs.mkShell {
            packages = [
              snix.packages.${system}.snix
              self.packages.${system}.crosvm-super
            ];
          };
        }
      );
    };
}
