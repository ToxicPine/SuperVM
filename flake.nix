{
  description = "crosvm and Snix components for memory-efficient NixOS guests.";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    crosvm-src = {
      url = "git+https://chromium.googlesource.com/crosvm/crosvm?ref=main&rev=4cfcb4055c6227cfbe57d7002858de58524ba02f&submodules=1";
      flake = false;
    };
    snix-src = {
      url = "git+https://git.snix.dev/snix/snix.git?rev=1ec7a4a4666342e07b7eb9eaf90fa9913ec8fd92";
      flake = false;
    };

  };

  outputs =
    {
      self,
      nixpkgs,
      crosvm-src,
      snix-src,
    }:
    let
      inherit (nixpkgs) lib;
      linuxSystems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forLinux = lib.genAttrs linuxSystems;
      snixBuild = import ./snix/package.nix { inherit nixpkgs snix-src; };
      components = forLinux (system: {
        vmm = import ./vmm/package.nix {
          pkgs = nixpkgs.legacyPackages.${system};
          inherit crosvm-src;
        };
        snix = snixBuild.packageFor system;
      });

      integration = import ./nix {
        inherit nixpkgs;
        snixPackageFor = system: components.${system}.snix;
      };

      commands = {
        vmm = "crosvm";
        snix = "snix";
      };
    in
    {
      packages = forLinux (
        system:
        components.${system}
        // {
          guest-boot-artifacts = integration.lib.mkBootArtifacts {
            configuration = integration.lib.exampleGuestFor system;
          };
        }
      );

      apps = forLinux (
        system:
        lib.mapAttrs (name: binary: {
          type = "app";
          program = "${components.${system}.${name}}/bin/${binary}";
        }) commands
      );

      checks = lib.genAttrs (linuxSystems ++ [ "aarch64-darwin" ]) (
        system:
        (components.${system} or { })
        // {
          snix-castore-fs =
            (snixBuild.checksFor (snixBuild.depotFor system) nixpkgs.legacyPackages.${system}).castore-fs;
        }
      );

      devShells = forLinux (system: {
        default = nixpkgs.legacyPackages.${system}.mkShell {
          packages = builtins.attrValues components.${system};
        };
      });

      nixosModules = integration.modules;
      overlays.default = _final: prev: {
        crosvm = self.packages.${prev.stdenv.hostPlatform.system}.vmm;
        inherit (self.packages.${prev.stdenv.hostPlatform.system}) snix;
      };
      lib.supervm = integration.lib // {
        inherit snixBuild;
      };
    };
}
