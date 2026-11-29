{
  lib,
  stdenv,
  binutils,
  callPackage,
  python3,
  runCommand,
  guestKernel,
}:

assert stdenv.hostPlatform.system == "aarch64-linux";
runCommand "supervm-arm64-seal-fixture"
  {
    nativeBuildInputs = [
      binutils
      python3
    ];
    passthru.guestKernel = guestKernel;
  }
  ''
    mkdir -p "$out"
    python3 ${./arm64-fixture-map.py} ${guestKernel.out}/Image ${guestKernel.dev}/vmlinux \
      --nm ${lib.getBin binutils}/bin/nm --payload-base 0x80000000 > layout.json
    python3 ${./image.py} ${guestKernel.out}/Image "$out/kernel" layout.json
    ln -s ${callPackage ./fixture-initrd.nix { }} "$out/initrd"
  ''
