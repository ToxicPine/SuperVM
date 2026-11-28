#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname -- "$0")/.."
source super/cli/launch.sh
pool=$(mktemp -d)
trap 'rm -rf "$pool"' EXIT
touch "$pool/1024" "$pool/1025"
chmod 444 "$pool/1024" "$pool/1025"

# Exercise real flock semantics on hosts without the util-linux CLI.
if ! command -v flock >/dev/null; then
  flock() {
    [[ $1 == -n ]]
    "${PYTHON:-python3}" -c '
import fcntl, sys
try:
    fcntl.flock(int(sys.argv[1]), fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit(1)
' "$2"
  }
fi
reserve_pooled_vsock_cid "$pool" 2 0
[[ $vsock_cid == 1024 ]]
(
  exec 6<&-
  reserve_pooled_vsock_cid "$pool" 2 0
  [[ $vsock_cid == 1025 ]]
  (
    exec 6<&-
    result=0
    reserve_pooled_vsock_cid "$pool" 2 0 || result=$?
    [[ $result == 1 ]]
  )
)
exec 6<&-
reserve_pooled_vsock_cid "$pool" 2 0
[[ $vsock_cid == 1024 ]]
