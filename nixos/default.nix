{
  nixpkgs,
  microvm,
  snixPackageFor,
}:

let
  guestKernelFor =
    system:
    let
      pkgs = nixpkgs.legacyPackages.${system};
    in
    import ./guest-kernel.nix {
      inherit (pkgs) lib linux_latest;
      inherit system;
    };

  overlayStore = ./overlay-store.nix;
in
{
  modules = {
    inherit overlayStore;
    host =
      { lib, pkgs, ... }:
      {
        imports = [ ./host.nix ];
        services.supervm.snixPackage = lib.mkDefault (snixPackageFor pkgs.stdenv.hostPlatform.system);
      };
  };

  lib = {
    inherit guestKernelFor;

    mkBootArtifacts = import ./mk-boot-artifacts.nix {
      inherit (nixpkgs) lib;
      inherit guestKernelFor;
      templateModules = import ./template.nix {
        inherit microvm;
        overlayStoreModule = overlayStore;
      };
      defaultGuestConfigurationFor = system: import ./default-guest.nix { inherit nixpkgs system; };
    };

    x86SealFixtureInitrd =
      nixpkgs.legacyPackages.x86_64-linux.callPackage ./kernel-image-ranges/fixture-initrd.nix
        { };

    # Seal-only fixture; not part of the ARM64 development boot bundle.
    arm64SealFixture =
      nixpkgs.legacyPackages.aarch64-linux.callPackage ./kernel-image-ranges/arm64-fixture.nix
        {
          guestKernel = guestKernelFor "aarch64-linux";
        };
  };
}
