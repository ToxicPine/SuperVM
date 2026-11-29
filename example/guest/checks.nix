{
  flake,
  pkgs,
  system,
}:
let
  inherit (flake.inputs.nixpkgs) lib;
  systems = [
    "x86_64-linux"
    "aarch64-linux"
  ];
  modes = [
    "never"
    "inode"
    "always"
  ];
  exampleBundle =
    system: daxMode:
    flake.lib.mkBootArtifacts {
      configuration = import ./configuration.nix {
        nixpkgs = flake.inputs.nixpkgs;
        inherit system;
      };
      inherit daxMode;
    };
  commonDescriptor =
    system: mode: boot:
    boot.version == 1
    && boot.architecture == system
    && boot.daxMode == mode
    && boot.requiredHostPageBytes == 4096
    && boot.guestPageBytes == 4096
    && boot.daxAllocationBytes == (if mode == "never" then null else 65536)
    && boot.sealing == "guest-report-text-v1"
    && !boot.storeOnDisk
    && builtins.length boot.volumes == 1;
  evaluation = {
    bootArtifacts =
      assert builtins.all (
        system:
        let
          default = flake.packages.${system}.default;
          state = builtins.head default.bootDescriptor.volumes;
          withoutDax = exampleBundle system "never";
        in
        default.drvPath == (exampleBundle system "always").drvPath
        && withoutDax.drvPath != default.drvPath
        && state.initialSizeMiB == 4096
        && state.fsType == "ext4"
        && !state.readOnly
        && !(state ? image)
        && builtins.all (
          mode:
          let
            bundle = exampleBundle system mode;
            body = bundle.buildCommand;
            kernel = if system == "x86_64-linux" then "/vmlinux " else "/Image ";
          in
          commonDescriptor system mode bundle.bootDescriptor
          && builtins.all (part: lib.hasInfix part body) [
            ''"$out/system"''
            ''"$out/base-initrd"''
            ''"$out/boot.json"''
            ''"$out/cmdline"''
            kernel
          ]
          && builtins.all (part: !lib.hasInfix part body) [
            "microvm-run"
            "unused-supervm"
            "state.img"
            ''"$out/ranges.json"''
          ]
        ) modes
      ) systems;
      true;

    customProfile =
      let
        configuration = lib.nixosSystem {
          system = "x86_64-linux";
          modules = [
            {
              system.stateVersion = "24.05";
              supervm.stateVolumeMiB = 8192;
            }
          ];
        };
        boot =
          (flake.lib.mkBootArtifacts {
            inherit configuration;
            daxMode = "never";
          }).bootDescriptor;
        state = builtins.head boot.volumes;
      in
      assert commonDescriptor "x86_64-linux" "never" boot;
      assert state.initialSizeMiB == 8192 && !(state ? image);
      true;

    # Only the isolated bundle carries a database of its closure, and tells
    # the guest where to find it.
    lowerStoreMetadata =
      let
        inherit (flake.packages.${system}) default isolated;
        carriesState = bundle: lib.hasInfix ''"$out/lower-store-state"'' bundle.buildCommand;
        namesState =
          bundle:
          builtins.any (lib.hasPrefix "supervm.lower_state=/nix/store/") bundle.bootDescriptor.kernelParams;
      in
      assert default.bootDescriptor.lowerStoreMetadata == "host";
      assert !carriesState default && !namesState default;
      assert isolated.bootDescriptor.lowerStoreMetadata == "bundle";
      assert carriesState isolated && namesState isolated;
      true;
  };
in
assert evaluation.bootArtifacts && evaluation.customProfile && evaluation.lowerStoreMetadata;
pkgs.runCommand "supervm-example-boot-check" { nativeBuildInputs = [ pkgs.python3 ]; } ''
  python3 - ${flake.packages.${system}.default} ${system} <<'PY'
  import json
  from pathlib import Path
  import sys

  bundle = Path(sys.argv[1])
  boot = json.loads((bundle / "boot.json").read_text())
  assert boot["version"] == 1
  assert boot["architecture"] == sys.argv[2]
  assert boot["daxMode"] == "always"
  assert boot["guestPageBytes"] == 4096
  assert boot["daxAllocationBytes"] == 65536
  assert boot["virtiofsTag"]
  assert not boot["storeOnDisk"]
  [state] = boot["volumes"]
  assert state["fsType"] == "ext4" and not state["readOnly"]
  assert state["initialSizeMiB"] == 4096 and "image" not in state
  for name in ("kernel", "base-initrd"):
      assert (bundle / name).stat().st_size > 0, name
  assert not (bundle / "ranges.json").exists()
  assert boot["requiredHostPageBytes"] == 4096
  kernel = bundle / "kernel"
  with kernel.open("rb") as stream:
      header = stream.read(64)
  if sys.argv[2] == "x86_64-linux":
      assert boot["sealing"] == "guest-report-text-v1"
      assert header.startswith(b"\x7fELF")
  else:
      assert boot["sealing"] == "guest-report-text-v1"
      assert header[56:60] == b"ARM\x64"
  system = (bundle / "system").resolve()
  assert (system / "init").is_file()
  assert f"init={system}/init" in boot["kernelParams"]
  cmdline = (bundle / "cmdline").read_text()
  assert cmdline == "console=ttyS0 reboot=k panic=1 " + " ".join(boot["kernelParams"]) + "\n"
  PY
  touch "$out"
''
