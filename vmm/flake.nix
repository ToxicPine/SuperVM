{
  description = "crosvm with selectively private guest RAM regions and boot memory sealing";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/624af665418d3c65d544145b4d34ad696439570e";

    crosvm-src = {
      url = "git+https://chromium.googlesource.com/crosvm/crosvm?ref=main&rev=4cfcb4055c6227cfbe57d7002858de58524ba02f&submodules=1";
      flake = false;
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      crosvm-src,
      ...
    }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = nixpkgs.lib.genAttrs systems;

      overlay = final: prev: {
        crosvm-super = prev.crosvm.overrideAttrs (old: {
          pname = "crosvm-super";
          version = "0-unstable-2026-11-25";
          src = crosvm-src;
          cargoDeps = final.rustPlatform.importCargoLock {
            lockFile = "${crosvm-src}/Cargo.lock";
          };
          # SuperVM uses raw block devices, serial, vsock, and a generic
          # vhost-user virtio-fs frontend. Keep balloon because microvm.nix
          # uses its --no-balloon flag when the device is off, and net for
          # guest profiles with TAP interfaces. With no default features,
          # optional devices including virtio_wl, audio, gpu, and vtpm stay off.
          cargoBuildNoDefaultFeatures = true;
          cargoBuildFeatures = [
            "balloon"
            "net"
          ];
          cargoCheckNoDefaultFeatures = true;
          cargoCheckFeatures = [
            "balloon"
            "net"
          ];
          patches = (old.patches or [ ]) ++ [
            ./patches/0001-base-add-private-anonymous-mappings.patch
            ./patches/0002-vm_memory-support-private-anonymous-regions.patch
            ./patches/0003-vm_memory-span-adjacent-regions.patch
            ./patches/0004-x86_64-coalesce-adjacent-E820-entries.patch
            ./patches/0005-crosvm-add-selective-private-RAM.patch
            ./patches/0006-crosvm-name-private-guest-RAM-regions-for-host-accou.patch
            ./patches/0007-crosvm-seal-direct-boot-memory-before-enabling-KSM.patch
            ./patches/0008-crosvm-require-a-negotiated-window-for-DAX-virtio-fs.patch
            ./patches/0009-validate-guest-seal-reports.patch
            ./patches/0010-plan-guest-seal-slots.patch
            ./patches/0011-use-one-slot-selection-for-sealing.patch
            ./patches/0012-stage-seal-report.patch
            ./patches/0013-explicit-seal-selection.patch
            ./patches/0014-wire-x86-seal-report.patch
            ./patches/0015-require-seal-report.patch
            ./patches/0016-add-seal-only-policy.patch
            ./patches/0017-snix-control-probe.patch
            ./patches/0018-common-seal-protection-granularity.patch
            ./patches/0019-preflight-private-slot-inventory.patch
            ./patches/0020-bound-private-ram-map-input.patch
            ./patches/0021-preflight-kvm-private-slot-limit.patch
            ./patches/0022-private-boot-seal-control-channel.patch
            ./patches/0023-bound-seal-vcpu-acknowledgements.patch
            ./patches/0024-preserve-adjacent-private-ram-slots.patch
            ./patches/0025-test-native-kvm-slot-seal.patch
            ./patches/0026-test-arm64-image-private-ram.patch
            ./patches/0027-arm64-seal-mmio.patch
            ./patches/0028-vsock-cid-pool.patch
            ./patches/0029-sort-supervm-cli-fields.patch
            ./patches/0030-gate-fdt-layout-test-to-arm64.patch







          ];
        });

        crosvm = final.crosvm-super;
      };
    in
    {
      overlays.default = overlay;

      packages = forAllSystems (
        system:
        let
          pkgs = import nixpkgs {
            inherit system;
            overlays = [ overlay ];
          };
        in
        {
          default = pkgs.crosvm-super;
          crosvm = pkgs.crosvm-super;
          inherit (pkgs) crosvm-super;
        }
      );

      checks = forAllSystems (system: {
        build = self.packages.${system}.default;
      });
    };
}
