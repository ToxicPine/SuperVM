#!/usr/bin/env bash
# Boot the pinned x86 kernel in crosvm without Snix, disks or networking.
set -euo pipefail
root=$(cd "$(dirname -- "$0")/.." && pwd)
if [[ $# != 3 ]]; then
  echo "usage: $0 KERNEL_RANGES_DIR FIXTURE_INITRD NEW_EVIDENCE_DIR (CROSVM defaults to crosvm)" >&2
  exit 2
fi
if [[ $(uname -s) != Linux || $(uname -m) != x86_64 || $(getconf PAGESIZE) != 4096 ]]; then
  echo 'native-x86-seal: requires x86_64 Linux with 4 KiB host pages' >&2
  exit 2
fi
map=$1/ranges.json kernel=$1/kernel-image initrd=$2 evidence=$3
py=${PYTHON:-python3}
"$py" "$root/tests/kvm-preflight.py"
vmm=$(command -v "${CROSVM:-crosvm}")
for file in "$map" "$kernel" "$initrd"; do test -s "$file"; done
sealed_kib=$("$py" - "$map" <<'PY'
import json
import sys

with open(sys.argv[1]) as f:
    manifest = json.load(f)
assert manifest['schemaVersion'] == 1 and manifest['pageSize'] == 4096
lengths = [r['length'] for r in manifest['ranges']]
assert lengths and all(type(n) is int and n > 0 and n % 4096 == 0 for n in lengths)
print(sum(lengths) // 1024)
PY
)
umask 077
mkdir -- "$evidence"
work=$(mktemp -d /tmp/supervm-x86-seal.XXXXXXXX)
pid=
cleanup() {
  if [[ -n $pid ]]; then
    # The direct child is not waited/reaped until teardown.
    "$vmm" stop "$work/control.sock" >/dev/null 2>&1 || :
    kill -KILL "$pid" 2>/dev/null || :
    wait "$pid" 2>/dev/null || :
  fi
  rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
cp -- "$map" "$evidence/private-map.json"
"$vmm" run --hypervisor kvm --disable-sandbox --suspended-vcpus -m 512 -c 2 \
  --serial type=stdout,console=true -s "$work/control.sock" -p 'console=ttyS0 panic=-1' \
  --private-ram-seal --private-ram-map "$evidence/private-map.json" \
  --initrd "$initrd" "$kernel" >"$evidence/serial.log" 2>"$evidence/crosvm.log" &
pid=$!
deadline=$((SECONDS + 20))
until [[ -S $work/control.sock ]]; do
  if (( SECONDS >= deadline )) || ! kill -0 "$pid" 2>/dev/null; then
    echo "native-x86-seal: crosvm did not become ready; see $evidence/crosvm.log" >&2
    exit 1
  fi
  sleep .1
done
CROSVM="$vmm" X86_GUEST_LOG="$evidence/serial.log" \
  bash "$root/tests/native-seal-transition.sh" "$pid" "$work/control.sock" "$sealed_kib" 0 \
  "$evidence/transition" seal-only
deadline=$((SECONDS + 20))
until grep -Fq 'SuperVM seal fixture entered userspace' "$evidence/serial.log"; do
  if (( SECONDS >= deadline )) || ! kill -0 "$pid" 2>/dev/null; then
    echo "native-x86-seal: init did not run; see $evidence/serial.log" >&2
    exit 1
  fi
  sleep .1
done
printf 'PASS: patched x86 kernel sealed and entered userspace (KSM off)\n'
