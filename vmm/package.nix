{ pkgs, crosvm-src }:

let
  features = [
    "balloon"
    "net"
  ];
  # Attribute names are sorted, preserving the numbered patch order.
  supervmPatches = map (name: ./patches + "/${name}") (
    builtins.filter (name: builtins.match "[0-9][0-9][0-9][0-9]-.*[.]patch" name != null) (
      builtins.attrNames (builtins.readDir ./patches)
    )
  );
in
pkgs.crosvm.overrideAttrs (old: {
  pname = "crosvm-super";
  version = "0-unstable-2026-11-25";
  src = crosvm-src;
  cargoDeps = pkgs.rustPlatform.importCargoLock {
    lockFile = "${crosvm-src}/Cargo.lock";
  };
  # SuperVM uses raw block devices, serial, vsock, and a generic
  # vhost-user virtio-fs frontend. Keep balloon for reporting and net for TAP devices. With no default features,
  # optional devices including virtio_wl, audio, gpu, and vtpm stay off.
  cargoBuildNoDefaultFeatures = true;
  cargoBuildFeatures = features;
  cargoCheckNoDefaultFeatures = true;
  cargoCheckFeatures = features;
  # The root package's tests do not reach the guest memory code the seal
  # patches change, so name that crate as well.
  cargoTestFlags = [
    "--package"
    "crosvm"
    "--package"
    "vm_memory"
  ];
  patches = (old.patches or [ ]) ++ supervmPatches;
  passthru = (old.passthru or { }) // {
    inherit supervmPatches;
  };
})
