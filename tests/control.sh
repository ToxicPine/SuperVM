#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname -- "$0")/.."
source super/cli/arguments.sh
source super/cli/runtime.sh
source super/cli/launch.sh
work=$(mktemp -d /tmp/svmc.XXXXXX)
trap 'rm -rf "$work"' EXIT
export XDG_RUNTIME_DIR="$work"
realpath() { [[ $1 == -m ]]; printf '%s\n' "$2"; }
parse_arguments stats "$work/state"
resolve_runtime_paths
if (run_control); then
  echo 'a missing VM must not report success' >&2
  exit 1
fi
[[ ! -e $runtime_dir ]]
mkdir -p "$vm_runtime_dir"
"${PYTHON:-python3}" - "$crosvm_control_socket" <<'PY'
import socket, sys
with socket.socket(socket.AF_UNIX) as sock:
    sock.bind(sys.argv[1])
PY
timeout() {
  [[ $# == 4 && $1 == 5s && $2 == crosvm && $4 == "$crosvm_control_socket" ]]
  printf '%s\n' "$3"
}
[[ $(run_control) == balloon_stats ]]
parse_arguments shutdown "$work/state"
[[ $(run_control) == powerbtn ]]
[[ ! -e $work/state ]]
