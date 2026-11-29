#!/usr/bin/env bash
# Run one disposable VM without Snix, networking, or writable disks.
set -euo pipefail
root=$(cd "$(dirname -- "$0")/.." && pwd)
if [[ $# != 2 ]]; then
  echo "usage: $0 FIXTURE_DIR NEW_EVIDENCE_DIR (CROSVM defaults to crosvm)" >&2
  exit 2
fi
if [[ $(uname -s) != Linux || $(uname -m) != aarch64 || $(getconf PAGESIZE) != 4096 ]]; then
  echo 'native-arm64-seal: requires ARM64 Linux with 4 KiB host pages' >&2
  exit 2
fi
if [[ ! -r /dev/kvm || ! -w /dev/kvm ]]; then
  echo 'native-arm64-seal: missing read/write access to /dev/kvm' >&2
  exit 2
fi
fixture=$1 evidence=$2
command -v fdtget >/dev/null || { echo "native-arm64-seal: fdtget (dtc) is required" >&2; exit 2; }
vmm=$(command -v "${CROSVM:-crosvm}")
for file in kernel initrd private-map.json; do test -s "$fixture/$file"; done
umask 077
mkdir -- "$evidence"
# Keep the socket out of arbitrarily long evidence directory paths.
work=$(mktemp -d /tmp/supervm-arm64-seal.XXXXXXXX)
pid=
cleanup() {
  if [[ -n $pid ]]; then
    kill -KILL "$pid" 2>/dev/null || :
    wait "$pid" 2>/dev/null || :
  fi
  rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
cp -- "$fixture/private-map.json" "$evidence/private-map.json"
"$vmm" run --hypervisor kvm --disable-sandbox --suspended-vcpus -m 512 -c 2 \
  --serial type=stdout,console=true \
  --fdt-position end --dump-device-tree-blob "$evidence/guest.dtb" \
  -s "$work/control.sock" -p 'console=ttyS0 nokaslr panic=-1' \
  --private-ram-seal --private-ram-map "$evidence/private-map.json" \
  --initrd "$fixture/initrd" "$fixture/kernel" \
  >"$evidence/serial.log" 2>"$evidence/crosvm.log" &
pid=$!
deadline=$((SECONDS + 15))
until [[ -S $work/control.sock ]]; do
  if (( SECONDS >= deadline )) || ! kill -0 "$pid" 2>/dev/null; then
    echo "native-arm64-seal: crosvm did not become ready; see $evidence/crosvm.log" >&2
    exit 1
  fi
  sleep 0.1
done
CROSVM="$vmm" ARM64_GUEST_LOG="$evidence/serial.log" \
  ARM64_PRIVATE_MAP="$evidence/private-map.json" \
  bash "$root/tests/native-seal-transition.sh" "$pid" "$work/control.sock" 4 0 \
  "$evidence/transition" seal-only
# The seal completion must not prevent normal boot from reaching init.
deadline=$((SECONDS + 15))
until grep -Fq 'SuperVM ARM64 fixture entered userspace' "$evidence/serial.log"; do
  if (( SECONDS >= deadline )) || ! kill -0 "$pid" 2>/dev/null; then
    echo "native-arm64-seal: init did not run; see $evidence/serial.log" >&2
    exit 1
  fi
  sleep 0.1
done
"${PYTHON:-python3}" "$root/tests/arm64-seal-dtb.py" "$evidence/guest.dtb" \
  "$evidence/private-map.json" > "$evidence/geometry.txt"
