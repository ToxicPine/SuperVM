# Compile every object the guest kernel patches touch, with the configured
# x86_64 and ARM64 kernels, on an x86_64 Linux build host. This takes minutes
# where the kernels take an hour.
let
  f = builtins.getFlake ("path:" + toString ../.);
  pkgs = f.inputs.nixpkgs.legacyPackages.x86_64-linux;
  armPkgs = pkgs.pkgsCross.aarch64-multiplatform;
  armKernel = import ../guest/kernel.nix {
    inherit (armPkgs) lib linux_latest;
    system = "aarch64-linux";
  };
  objects = [
    "init/main.o"
    "init/supervm_seal.o"
    "drivers/dax/super.o"
    "fs/fuse/dax.o"
    "fs/fuse/virtio_fs.o"
  ];
  compile =
    kernel: extra:
    kernel.overrideAttrs (_: {
      pname = "supervm-patched-kernel-objects";
      outputs = [ "out" ];
      buildFlags = objects ++ extra;
      installPhase = "mkdir -p $out; cp --parents ${toString (objects ++ extra)} .config $out/";
      dontFixup = true;
    });
in
[
  (compile (f.lib.supervm.guestKernelFor "x86_64-linux") [ "arch/x86/kernel/alternative.o" ])
  (compile armKernel [ ])
]
