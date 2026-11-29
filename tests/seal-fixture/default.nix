{
  stdenv,
  callPackage,
  runCommand,
  guestKernel,
}:

let
  isArm64 = stdenv.hostPlatform.isAarch64;
  image = if isArm64 then "${guestKernel.out}/Image" else "${guestKernel.dev}/vmlinux";
in
runCommand "supervm-seal-fixture" { passthru = { inherit guestKernel; }; } ''
  mkdir -p "$out"
  ln -s ${image} "$out/kernel"
  ln -s ${callPackage ./initrd.nix { }} "$out/initrd"
''
