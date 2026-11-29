# Compile the shared Linux sealing hook with the configured x86_64 and ARM64
# kernels on an x86_64 Linux build host.
let
  f = builtins.getFlake ("path:" + toString ../.);
  pkgs = f.inputs.nixpkgs.legacyPackages.x86_64-linux;
  armPkgs = pkgs.pkgsCross.aarch64-multiplatform;
  armKernel = import ../guest/kernel.nix {
    inherit (armPkgs) lib linux_latest;
    system = "aarch64-linux";
  };
  compileHook =
    kernel:
    kernel.overrideAttrs (_: {
      pname = "supervm-seal-hook";
      outputs = [ "out" ];
      buildFlags = [ "init/main.o" ];
      installPhase = "mkdir -p $out; cp init/main.o .config $out/";
      dontFixup = true;
    });
in
map compileHook [
  (f.lib.supervm.guestKernelFor "x86_64-linux")
  armKernel
]
