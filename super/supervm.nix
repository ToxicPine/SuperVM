# Package the small sourced modules that implement the SuperVM command.

{
  stdenv,
  writeText,
  writeShellApplication,
  nix,
  coreutils,
  util-linux,
  python3,
  gawk,
  gnugrep,
  findutils,
  snix,
  crosvm,
  self,
}:

let
  arguments = writeText "supervm-arguments.sh" (builtins.readFile ./cli/arguments.sh);
  runtime = writeText "supervm-runtime.sh" (builtins.readFile ./cli/runtime.sh);
  prepare = writeText "supervm-prepare.sh" (builtins.readFile ./cli/prepare.sh);
  launch = writeText "supervm-launch.sh" (builtins.readFile ./cli/launch.sh);
in
writeShellApplication {
  name = "supervm";
  passthru.sourceFlake = self;
  runtimeInputs = [
    nix
    coreutils
    util-linux
    python3
    gawk
    gnugrep
    findutils
    snix
    crosvm
  ];
  inheritPath = false;
  extraShellCheckFlags = [
    "--enable=all"
    "--external-sources"
  ];
  text = ''
    readonly SUPERVM_SYSTEM=${stdenv.hostPlatform.system}
    readonly SUPERVM_PRIVATE_INITRD=${./boot/private-initrd.py}
    readonly SUPERVM_OWNED_WORKER=${./boot/owned-worker.py}
    readonly SUPERVM_STOP_PROCESS=${./boot/stop-process.py}
    readonly SUPERVM_CHECK_KVM=${./boot/check-kvm.py}
    readonly SUPERVM_FLAKE=${self}

    source ${arguments}
    source ${runtime}
    source ${prepare}
    source ${launch}

    parse_arguments "''${@}"
    if [[ ''${subcommand} == stats || ''${subcommand} == shutdown ]]; then
      run_control
      exit
    fi
    initialize

    case "''${subcommand}" in
      prepare) run_prepare ;;
      launch) run_launch ;;
      *) fail "internal error: unknown subcommand ''${subcommand}" ;;
    esac
  '';

  meta.description = "Prepare or boot a NixOS MicroVM with persistent private state";
}
