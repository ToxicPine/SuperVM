{ nixpkgs, snix-src }:

let
  inherit (nixpkgs) lib;

  patches = map (name: ./patches/series + "/${name}") (
    builtins.filter (lib.hasSuffix ".patch") (builtins.attrNames (builtins.readDir ./patches/series))
  );

  patchedSource =
    pkgs:
    pkgs.applyPatches {
      name = "snix-source-patched";
      src = snix-src;
      inherit patches;
      postPatch = ''
        cp -R ${./cli-supervm} snix/cli/supervm
        cp -R ${./supervm-fs} snix/supervm-fs
      '';
    };

  # Applying textual source patches does not require a target-system
  # builder. A separate source system allows inspecting Linux derivations
  # from Darwin; production package outputs retain their native defaults.
  depotForSourceSystem =
    sourceSystem: system:
    import (patchedSource nixpkgs.legacyPackages.${sourceSystem}) {
      localSystem = system;
    };

  depotFor = system: depotForSourceSystem system system;

  # Corrections to two dependencies, applied to them as patches rather than
  # by modifying Snix's crate override machinery.
  dependencyPatches = {
    # fuse-backend-rs 0.14.0 already implements the FUSE 7.36 INIT_EXT layout
    # and per-inode DAX bits, but advertises protocol 7.33. It also reports its
    # DESTROY reply as empty.
    fuse-backend-rs = [
      ./patches/fuse-backend-rs/0001-fix-linux-advertise-FUSE-protocol-7.36.patch
      ./patches/fuse-backend-rs/0002-fix-server-report-the-length-of-the-DESTROY-reply.patch
    ];
    vhost = [ ./patches/vhost/0001-vhost_user-fix-SHMEM-protocol-feature-bit-to-22.patch ];
  };

  withVirtioFsAbiPatches =
    package:
    package.override (old: {
      crateOverrides =
        old.crateOverrides
        // (lib.mapAttrs (
          crate: patches: prev:
          let
            inherited = (old.crateOverrides.${crate} or (_: { })) prev;
          in
          inherited // { patches = (inherited.patches or [ ]) ++ patches; }
        ) dependencyPatches);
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
      storeCli = depot.snix.crates.workspaceMembers.snix-cli-store.build.override (old: {
        runTests = true;
        features = old.features ++ lib.optional linux "virtiofs";
      });
      supervmFs = depot.snix.crates.workspaceMembers.snix-supervm-fs.build.override {
        runTests = true;
        features = lib.optional linux "virtiofs";
      };
    in
    {
      castore-fs = if linux then withVirtioFsAbiPatches castoreFs else castoreFs;
      store-cli = if linux then withVirtioFsAbiPatches storeCli else storeCli;
      supervm-fs = if linux then withVirtioFsAbiPatches supervmFs else supervmFs;
    };

  cliFor =
    depot: pkgs:
    let
      linux = pkgs.stdenv.hostPlatform.isLinux;
      direct = depot.snix.crates.workspaceMembers.snix-cli-supervm.build.override (old: {
        runTests = true;
        features = old.features ++ lib.optional linux "virtiofs";
      });
      built = if linux then withVirtioFsAbiPatches direct else direct;
    in
    pkgs.runCommand "supervm-snix" { } ''
      install -Dm755 ${built}/bin/snix-supervm "$out/bin/snix"
    '';
in
{
  packageFor = system: cliFor (depotFor system) nixpkgs.legacyPackages.${system};

  # These operate on the same patched source and dependency ABI as the CLI.
  inherit
    checksFor
    cliFor
    depotFor
    depotForSourceSystem
    patches
    ;
}
