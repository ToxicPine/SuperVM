#!/usr/bin/env bash
set -euo pipefail

if (($# != 1)); then
  echo "usage: $0 PATH_TO_SNIX" >&2
  exit 2
fi

snix=$1
test_dir=$(cd -- "$(dirname -- "$0")" && pwd)
umask 077
work=$(mktemp -d /tmp/svm-store.XXXXXX)
store_pid=
metadata_pid=
relay_pid=

cleanup() {
  local status=$?
  for pid in "${relay_pid}" "${metadata_pid}" "${store_pid}"; do
    if [[ -n ${pid} ]]; then
      kill "${pid}" 2>/dev/null || true
      wait "${pid}" 2>/dev/null || true
    fi
  done
  if ((status != 0)); then
    cat "${work}"/*.log >&2 || true
  fi
  rm -rf "${work}"
}
trap cleanup EXIT

wait_for_socket() {
  local socket=$1 pid=$2
  for ((attempt = 0; attempt < 100; attempt++)); do
    [[ -S ${socket} ]] && return
    kill -0 "${pid}" 2>/dev/null || break
    sleep 0.05
  done
  echo "listener failed to appear at ${socket}" >&2
  return 1
}

printf 'authorized content\n' >"${work}/allowed"
printf 'other store content\n' >"${work}/hidden"
allowed=$(nix store add-file "${work}/allowed")
hidden=$(nix store add-file "${work}/hidden")
alias_path="${allowed%-allowed}-alias"
mkdir "${work}/blobs" "${work}/chunks"

"${snix}" store daemon -l "${work}/store.sock" \
  --blob-store-addr "objectstore+file:${work}/blobs" \
  --chunk-store-addr "objectstore+file:${work}/chunks" \
  --directory-service-addr "redb:${work}/dirs.redb" \
  --path-info-service-addr "redb:${work}/paths.redb" >"${work}/store.log" 2>&1 &
store_pid=$!
wait_for_socket "${work}/store.sock" "${store_pid}"

export BLOB_STORE_ADDR="grpc+unix:${work}/store.sock"
export CHUNK_STORE_ADDR=${BLOB_STORE_ADDR}
export DIRECTORY_SERVICE_ADDR=${BLOB_STORE_ADDR}
export PATH_INFO_SERVICE_ADDR=${BLOB_STORE_ADDR}
nix path-info --json --json-format 1 --recursive "${allowed}" "${hidden}" |
  "${snix}" store upload reference-graph -

# A valid closure must not make unsupported transports available.
for address in "" "127.0.0.1:0"; do
  "${PYTHON:-python3}" - "${snix}" "${allowed}" "${address}" <<'PYTEST'
import subprocess
import sys

binary, root, address = sys.argv[1:]
args = [binary, "nix-daemon", "--closure-root", root]
if address:
    args += ["-l", address]
result = subprocess.run(args, capture_output=True, text=True, timeout=8)
expected = "Unix socket path or native vsock" if address else "explicit guest listener address"
assert result.returncode != 0 and expected in result.stderr, result.stderr
PYTEST
done

# A malformed or noncanonical root must fail admission, not fall back to
# an unrestricted store or publish a socket.
for root in "not-a-store-path" "${alias_path}"; do
  rejected="${work}/rejected.sock"
  if "${PYTHON:-python3}" - "${snix}" "${root}" "${rejected}" >"${work}/rejected.log" 2>&1 <<'PYTEST'
import subprocess
import sys

result = subprocess.run(
    [sys.argv[1], "nix-daemon", "-l", sys.argv[3], "--closure-root", sys.argv[2]],
    timeout=8,
)
sys.exit(result.returncode)
PYTEST
  then
    echo "listener accepted invalid closure root ${root}" >&2
    exit 1
  fi
  [[ ! -S ${rejected} ]]
  if [[ ${root} == "${alias_path}" ]]; then
    grep -q 'missing closure path' "${work}/rejected.log"
  else
    grep -q 'InvalidInput' "${work}/rejected.log"
  fi
done

printf '%032d' 1 >"${work}/token"
printf '%032d' 2 >"${work}/wrong-token"
printf '%031d' 1 >"${work}/short-token"
printf '%033d' 1 >"${work}/long-token"
for invalid in short-token long-token; do
  # The daemon may not bind an endpoint with an invalid credential. Running
  # with an invalid socket parent also prevents a regression from hanging here.
  if "${snix}" nix-daemon -l "${work}/missing/meta.sock" --closure-root "${allowed}" \
    --metadata-token-file "${work}/${invalid}" >"${work}/${invalid}.log" 2>&1; then
    echo "listener accepted ${invalid}" >&2
    exit 1
  fi
  grep -q 'metadata token must be 32 bytes' "${work}/${invalid}.log"
done

RUST_LOG=error "${snix}" nix-daemon -l "${work}/meta.sock" --closure-root "${allowed}" \
  --metadata-token-file "${work}/token" >"${work}/metadata.log" 2>&1 &
metadata_pid=$!
wait_for_socket "${work}/meta.sock" "${metadata_pid}"

if nix path-info --store "unix://${work}/meta.sock" "${allowed}" >/dev/null 2>&1; then
  echo "listener accepted a Nix client without a token" >&2
  exit 1
fi
grep -q 'nix-daemon handshake timed out' "${work}/metadata.log"

start_relay() {
  local socket=$1 token=$2
  "${PYTHON:-python3}" "${test_dir}/unix-token-relay.py" "${socket}" "${work}/meta.sock" \
    "${token}" >"${socket}.log" 2>&1 &
  relay_pid=$!
  wait_for_socket "${socket}" "${relay_pid}"
}

start_relay "${work}/bad.sock" "${work}/wrong-token"
if nix path-info --store "unix://${work}/bad.sock" "${allowed}" >/dev/null 2>&1; then
  echo "listener accepted the wrong token" >&2
  exit 1
fi
grep -q 'wrong session token' "${work}/metadata.log"
kill "${relay_pid}"
wait "${relay_pid}" || true
relay_pid=

start_relay "${work}/relay.sock" "${work}/token"
remote="unix://${work}/relay.sock"
nix store info --json --store "${remote}" | "${PYTHON:-python3}" -c '
import json, sys
info = json.load(sys.stdin)
assert info.get("trusted") is False, info
'
nix path-info --store "${remote}" "${allowed}"
nix store dump-path "${allowed}" >"${work}/expected.nar"
nix store dump-path --store "${remote}" "${allowed}" >"${work}/remote.nar"
cmp "${work}/expected.nar" "${work}/remote.nar"

for denied in "${hidden}" "${alias_path}"; do
  if nix path-info --store "${remote}" "${denied}" >/dev/null 2>&1; then
    echo "unexpected metadata access to ${denied}" >&2
    exit 1
  fi
  if nix store dump-path --store "${remote}" "${denied}" >/dev/null 2>&1; then
    echo "unexpected NAR access to ${denied}" >&2
    exit 1
  fi
done

if nix copy --to "${remote}" "${hidden}" >/dev/null 2>&1; then
  echo "read-only listener accepted an upload" >&2
  exit 1
fi

# The listener must stop without waiting for a stalled token handshake.
"${PYTHON:-python3}" - "$metadata_pid" "$work/meta.sock" <<'PY'
import os
import signal
import socket
import sys

with socket.socket(socket.AF_UNIX) as client:
    client.settimeout(4)
    client.connect(sys.argv[2])
    client.sendall(b"partial")
    os.kill(int(sys.argv[1]), signal.SIGTERM)
    try:
        assert client.recv(1) == b""
    except ConnectionResetError:
        pass  # A cancelled read may leave unread token bytes.
PY
wait "$metadata_pid"
metadata_pid=
