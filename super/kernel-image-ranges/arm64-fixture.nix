{
  lib,
  stdenv,
  binutils,
  python3,
  runCommand,
  guestKernel,
}:

assert stdenv.hostPlatform.system == "aarch64-linux";
runCommand "supervm-arm64-seal-fixture"
  {
    nativeBuildInputs = [ binutils python3 ];
    passthru.guestKernel = guestKernel;
  }
  ''
    mkdir -p "$out"
    ln -s ${guestKernel.out}/Image "$out/kernel"
    python3 ${./arm64-fixture-map.py} "$out/kernel" ${guestKernel.dev}/vmlinux \
      --nm ${lib.getBin binutils}/bin/nm --payload-base 0x80000000 > "$out/private-map.json"
  ''
