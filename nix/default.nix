{
  nixpkgs,
  snixPackageFor,
}:

let
  guestKernelFor =
    system:
    let
      pkgs = nixpkgs.legacyPackages.${system};
    in
    import ../guest/kernel.nix {
      inherit (pkgs) lib linux_latest;
      inherit system;
    };

  overlayStore = ../guest/overlay-store.nix;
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

    sealFixtureFor =
      system:
      nixpkgs.legacyPackages.${system}.callPackage ../tests/seal-fixture {
        guestKernel = guestKernelFor system;
      };
  };
}
