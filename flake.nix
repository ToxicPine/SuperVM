{
  description = "Boot a NixOS microVM from one directory of persistent state.";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    snix.url = "path:./flakes/snix";
    snix.inputs.nixpkgs.follows = "nixpkgs";

    microvm-super.url = "github:ToxicPine/microvm.nix/supervm";
    microvm-super.inputs.nixpkgs.follows = "nixpkgs";

    crosvm-super.url = "path:./flakes/crosvm";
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
      sourceFlake = nixpkgs.lib.cleanSource ./.;
      systems = [
        "x86_64-linux"
      ];
      forAllSystems = nixpkgs.lib.genAttrs systems;

      defaultGuestConfigurationFor =
        system:
        import ./super/default-guest.nix {
          inherit nixpkgs system;
        };

      vmPackagesOverlay = _final: prev: {
        crosvm = crosvm-super.packages.${prev.stdenv.hostPlatform.system}.crosvm-super;
      };

      templateModules = import ./super/template.nix {
        overlayStoreModule = self.nixosModules.overlayStore;
        microvm = microvm-super;
      };

      supervmLauncherFor =
        system:
        nixpkgs.legacyPackages.${system}.callPackage ./super/supervm.nix {
          inherit (snix.packages.${system}) snix;
          crosvm = crosvm-super.packages.${system}.crosvm-super;
          self = sourceFlake;
        };

    in
    {
      packages = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          guestKernel = import ./super/guest-kernel.nix {
            inherit (pkgs) lib linux_latest;
          };
        in
        {
          inherit (snix.packages.${system}) snix;

          supervm = supervmLauncherFor system;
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

          guest-kernel-image-ranges = pkgs.callPackage ./super/kernel-image-ranges {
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
          imports = [ ./super/host.nix ];
          services.supervm.launcherPackage = lib.mkDefault (
            supervmLauncherFor pkgs.stdenv.hostPlatform.system
          );
          services.supervm.snixPackage = lib.mkDefault snix.packages.${pkgs.stdenv.hostPlatform.system}.snix;
        };
      nixosModules.overlayStore = ./super/overlay-store.nix;

      overlays.default = vmPackagesOverlay;

      apps = forAllSystems (system: {
        default = self.apps.${system}.supervm;
        vmm = {
          type = "app";
          program = "${self.packages.${system}.crosvm-super}/bin/crosvm";
          meta.description = "Run crosvm directly, without the SuperVM launcher";
        };
        snix = {
          type = "app";
          program = "${self.packages.${system}.snix}/bin/snix";
          meta.description = "Run the Snix storage and guest-serving CLI directly";
        };
        supervm = {
          type = "app";
          program = "${self.packages.${system}.supervm}/bin/supervm";
          meta.description = "Boot a SuperVM with persistent private state";
        };
      });

      # The prepare commands use this narrow evaluation API at run time so
      # runner construction stays pinned to this flake's inputs.
      lib = {
        # Explicit development entry point only; not a release package or app.
        supervm.arm64DevelopmentLauncher = supervmLauncherFor "aarch64-linux";

        supervm.arm64DevelopmentKernel =
          import ./super/arm64-boot-kernel.nix {
            inherit (nixpkgs.legacyPackages.aarch64-linux) lib linux_latest;
          };

        # Seal-only hardware fixture; not part of the default ARM64 boot bundle.
        supervm.arm64SealFixture =
          let
            pkgs = nixpkgs.legacyPackages.aarch64-linux;
          in
          pkgs.callPackage ./super/kernel-image-ranges/arm64-fixture.nix {
            guestKernel = self.lib.supervm.arm64DevelopmentKernel;
          };

        supervm.mkBootArtifacts =
          args:
          self.lib.supervm.mkRunner (
            args
            // {
              bootArtifactsOnly = true;
              upperStoreDir = "/unused-supervm-state";
              lowerStoreFsSocket = "/unused-supervm-fs.sock";
            }
          );

        supervm.mkRunner = import ./super/mk-runner.nix {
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
          crosvmSuper = crosvm-super.packages.${system}.crosvm-super;
          crosvmSuperCli = pkgs.runCommand "crosvm-super-cli" { } ''
            mkdir -p "$out/bin"
            ln -s ${crosvmSuper}/bin/crosvm "$out/bin/crosvm-super"
          '';
        in
        {
          default = pkgs.mkShell {
            packages = [
              snix.packages.${system}.snix
              crosvmSuperCli
            ];
          };
        }
      );
    };
}
