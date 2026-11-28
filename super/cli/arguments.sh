usage() {
  cat >&2 <<'USAGE'
usage: supervm prepare [--dax=MODE] [--profile=FLAKE#CONFIG] <upper-store-dir>
       supervm launch [--dax-window=BYTES] <upper-store-dir>
       supervm {stats|shutdown} <upper-store-dir>

  prepare   Build the guest and populate the shared store without booting.

  launch    Boot the most recently prepared guest for this state directory.

  stats     Query live crosvm balloon statistics as JSON.
  shutdown  Request guest shutdown through the virtual power button.

  --dax     DAX policy: never, inode, or always. Defaults to inode.

  --profile NixOS guest configuration to boot, as FLAKE#NAME. SuperVM merges
            its guest template over it. Defaults to a minimal configuration.

  --dax-window
            Size of the DAX window offered to the guest, in bytes; a multiple
            of 2 MiB. Guest page metadata is allocated only for populated
            16 MiB chunks and released when their last range is freed.
            Defaults to 1 GiB. Range reclaim starts at 80% occupancy.

  upper-store-dir
            Directory holding this VM's persistent private state. Created if
            absent; reusing one resumes that VM.
USAGE
  exit 2
}

fail() {
  echo "supervm: $*" >&2
  exit 1
}

parse_arguments() {
  (($# > 0)) || usage
  subcommand=$1
  shift
  case ${subcommand} in
    prepare | launch) ;;
    stats | shutdown)
      (($# == 1)) && [[ $1 != -* ]] || usage
      positionals=("$1")
      return
      ;;
    -h | --help) usage ;;
    *) usage ;;
  esac

  local LC_ALL=C
  dax_mode=inode
  dax_set=false
  dax_window=$((1024 * 1024 * 1024))
  dax_window_set=false
  profile=
  positionals=()
  while (($# > 0)); do
    case $1 in
      --dax=*)
        dax_mode=${1#--dax=}
        dax_set=true
        shift
        ;;
      --dax)
        (($# >= 2)) || usage
        dax_mode=$2
        dax_set=true
        shift 2
        ;;
      --dax-window=*)
        dax_window=${1#--dax-window=}
        dax_window_set=true
        shift
        ;;
      --dax-window)
        (($# >= 2)) || usage
        dax_window=$2
        dax_window_set=true
        shift 2
        ;;
      --profile=*)
        profile=${1#--profile=}
        [[ -n ${profile} ]] || usage
        shift
        ;;
      --profile)
        (($# >= 2)) || usage
        profile=$2
        [[ -n ${profile} ]] || usage
        shift 2
        ;;
      -h | --help)
        usage
        ;;
      --)
        shift
        positionals+=("$@")
        break
        ;;
      -*)
        usage
        ;;
      *)
        positionals+=("$1")
        shift
        ;;
    esac
  done

  case ${dax_mode} in
    never | inode | always) ;;
    *) usage ;;
  esac
  [[ -z ${profile} || ${profile} == ?*#?* ]] || usage
  [[ ${dax_window} =~ ^[1-9][0-9]*$ ]] || usage
  # Bash arithmetic wraps; validate the decimal input before evaluating it.
  if ((${#dax_window} > 19)) ||
    { ((${#dax_window} == 19)) && [[ $dax_window > 9223372036854775807 ]]; }; then
    fail "--dax-window exceeds the signed 64-bit byte range"
  fi
  ((dax_window % (2 * 1024 * 1024) == 0)) || usage
  ((${#positionals[@]} == 1)) || usage
  if [[ ${subcommand} == launch &&
    (${dax_set} == true || -n ${profile}) ]]; then
    usage
  fi
  if [[ ${subcommand} == prepare && ${dax_window_set} == true ]]; then
    usage
  fi
}
