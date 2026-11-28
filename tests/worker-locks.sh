#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname -- "$0")/.."
source super/cli/arguments.sh
source super/cli/launch.sh
work=$(mktemp -d /tmp/svml.XXXXXX)
trap 'rm -rf "$work"' EXIT
runtime_dir=$work
vm_runtime_dir=$work
vm_id=fixture
dax_mode=never
lower_store_tag=snix
system=/nix/store/example
lower_store_fs_socket=$work/socket
SUPERVM_OWNED_WORKER=unused
exec 4>"$work/index" 6>"$work/cid" 8>"$work/services" 9>"$work/upper"

process_start_time() { process_start_time_result=123; }
python3() {
  (: >&4) && (: >&9) || exit 41
  if (: >&6) 2>/dev/null || (: >&8) 2>/dev/null; then
    exit 42
  fi
  "${PYTHON:-python3}" - "$lower_store_fs_socket" <<'PY'
import socket, sys
with socket.socket(socket.AF_UNIX) as sock:
    sock.bind(sys.argv[1])
PY
  local marker=
  while (($#)); do
    if [[ $1 == --ready-file ]]; then marker=$2; break; fi
    shift
  done
  [[ $marker == "$work/filesystem.ready" ]]
  [[ ! -e $marker ]] || exit 43
  if [[ ${worker_fixture:-} == no-ready ]]; then
    # Leave a real socket pathname behind, but never signal readiness.
    # A launcher trusting socket-file presence would report success.
    sleep 0.2
    exit 44
  fi
  printf 'ready\n' >"$marker"
  # Wait for the launcher to observe readiness.
  while [[ ! -e $work/release ]]; do sleep 0.02; done
}
trap 'touch "$work/release"; if [[ -n ${fs_pid:-} ]]; then wait "$fs_pid" || :; fi; rm -rf "$work"' EXIT
start_vm_filesystem
touch "$work/release"
wait "$fs_pid"


rm -f "$lower_store_fs_socket"
# The first run left a readiness marker. A new launch must not reuse it.
[[ -f $work/filesystem.ready ]]
if (worker_fixture=no-ready; start_vm_filesystem) >"$work/no-ready.log" 2>&1; then
  echo 'launcher accepted a stale marker or an unready socket' >&2
  exit 1
fi
grep -F 'lower-store filesystem exited during startup' "$work/no-ready.log"
[[ -S $lower_store_fs_socket && ! -e $work/filesystem.ready ]]
