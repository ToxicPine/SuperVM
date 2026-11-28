{
  description = "Snix with indexed virtio-fs DAX support for SuperVM.";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    snix-src = {
      url = "git+https://git.snix.dev/snix/snix.git?rev=1ec7a4a4666342e07b7eb9eaf90fa9913ec8fd92";
      flake = false;
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      snix-src,
    }:
    let
      inherit (nixpkgs) lib;

      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = lib.genAttrs systems;
      checkSystems = systems ++ [ "aarch64-darwin" ];

      patches = map (name: ./patches/series + "/${name}") (
        builtins.filter (lib.hasSuffix ".patch") (builtins.attrNames (builtins.readDir ./patches/series))
      );

      patchedSource =
        pkgs:
        pkgs.applyPatches {
          name = "snix-source-patched";
          src = snix-src;
          inherit patches;
        };

      depotFor =
        system:
        import (patchedSource nixpkgs.legacyPackages.${system}) {
          localSystem = system;
        };

      libraries = [
        "build"
        "build-glue"
        "castore"
        "castore-http"
        "eval"
        "glue"
        "nar-bridge"
        "nix-compat"
        "nix-compat-derive"
        "nix-daemon"
        "serde"
        "store"
        "tracing"
      ];

      # fuse-backend-rs 0.14.0 already implements the FUSE 7.36 INIT_EXT
      # layout and per-inode DAX bits, but advertises protocol 7.33. Apply the
      # compatibility correction as a patch to that dependency rather than
      # modifying Snix's crate override machinery.
      fuseBackendRsAbiPatch = ./patches/fuse-backend-rs/0001-fix-linux-advertise-FUSE-protocol-7.36.patch;

      withVirtioFsAbiPatches =
        package:
        package.override (old: {
          crateOverrides =
            old.crateOverrides
            // (lib.mapAttrs
              (
                crate: patch: prev:
                let
                  inherited = (old.crateOverrides.${crate} or (_: { })) prev;
                in
                inherited // { patches = (inherited.patches or [ ]) ++ [ patch ]; }
              )
              {
                fuse-backend-rs = fuseBackendRsAbiPatch;
                vhost = ./patches/vhost/0001-vhost_user-fix-SHMEM-protocol-feature-bit-to-22.patch;
              }
            );
        });

      checksFor =
        depot: pkgs:
        let
          linux = pkgs.stdenv.hostPlatform.isLinux;
          castoreFs = depot.snix.crates.workspaceMembers.snix-castore.build.override {
            runTests = true;
            features = [
              "fs"
              "mocks"
            ]
            ++ lib.optional linux "virtiofs";
            testPreRun = ''
              export SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
            '';
          };
        in
        {
          castore-fs = if linux then withVirtioFsAbiPatches castoreFs else castoreFs;
        };

      snixCliFor =
        depot:
        depot.snix.cli.default-cli.override (old: {
          # Only these two command crates enable the virtiofs feature. Reuse
          # upstream's CLI composition so additions there flow through without
          # duplicating its package list here.
          paths = map (
            package:
            if
              builtins.elem package.crateName [
                "snix-cli-castore"
                "snix-cli-store"
              ]
            then
              withVirtioFsAbiPatches package
            else
              package
          ) old.paths;
        });
    in
    {
      packages = forAllSystems (
        system:
        let
          depot = depotFor system;
          snixCli = snixCliFor depot;
        in
        lib.genAttrs libraries (name: depot.snix.${name})
        // {
          # `virtiofs` is not a default feature of snix-cli-store; the combined
          # CLI is what enables it on Linux, and hence what provides
          # `snix store virtiofs`.
          default = snixCli;
          snix = snixCli;
        }
      );

      overlays.default = _final: prev: {
        inherit (self.packages.${prev.stdenv.hostPlatform.system}) snix;
      };

      checks = lib.genAttrs checkSystems (
        system: checksFor (depotFor system) nixpkgs.legacyPackages.${system}
      );

      lib = {
        inherit patches;
        snixSource = snix-src;

        inherit
          checksFor
          depotFor
          snixCliFor
          withVirtioFsAbiPatches
          ;
      };
    };
}
