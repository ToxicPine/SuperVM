#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname -- "$0")/.."
source super/cli/arguments.sh
source super/cli/runtime.sh
work=$(mktemp -d /tmp/svms.XXXXXX)
trap 'rm -rf "$work"' EXIT
XDG_RUNTIME_DIR=$work
SUPERVM_STORE_MODE=managed
sleep() { :; }
ensure_castore() { exit 41; }
stop_service() { exit 42; }
if (select_store_endpoint); then
  echo 'missing managed endpoint accepted' >&2
  exit 1
fi
mkdir "$work/supervm-store"
"${PYTHON:-python3}" - "$work/supervm-store/store.sock" <<'PY'
import socket, sys
with socket.socket(socket.AF_UNIX) as sock:
    sock.bind(sys.argv[1])
PY
flock() { :; }
prune_leases() { :; }
bind_runtime_state() { :; }
create_lease() { :; }
start_shared_services
[[ $BLOB_STORE_ADDR == "grpc+unix:$work/supervm-store/store.sock" ]]
[[ $CHUNK_STORE_ADDR == "$BLOB_STORE_ADDR" &&
   $DIRECTORY_SERVICE_ADDR == "$BLOB_STORE_ADDR" &&
   $PATH_INFO_SERVICE_ADDR == "$BLOB_STORE_ADDR" ]]
stop_shared_services_if_idle
