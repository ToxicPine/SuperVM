#!/usr/bin/env bash
# Boot a disposable seal fixture without Snix, disks or networking.
set -euo pipefail
root=$(cd "$(dirname -- "$0")/.." && pwd)
if [[ $# != 2 ]]; then
  echo "usage: $0 FIXTURE_DIR NEW_EVIDENCE_DIR (CROSVM defaults to crosvm)" >&2
  exit 2
fi
arch=$(uname -m)
if [[ $(uname -s) != Linux || ($arch != x86_64 && $arch != aarch64) || $(getconf PAGESIZE) != 4096 ]]; then
  echo 'native-seal requires x86_64 or ARM64 Linux with 4 KiB host pages' >&2
  exit 2
fi
fixture=$1 evidence=$2
py=${PYTHON:-python3}
"$py" "$root/tests/kvm-preflight.py"
vmm=$(command -v "${CROSVM:-crosvm}")
test -s "$fixture/kernel"
test -s "$fixture/initrd"
arch_args=()
cmdline='console=ttyS0 panic=-1'
if [[ $arch == aarch64 ]]; then
  command -v fdtget >/dev/null || { echo 'native-seal requires fdtget (dtc) on ARM64' >&2; exit 2; }
  arch_args=(--fdt-position end --dump-device-tree-blob "$evidence/guest.dtb")
fi

umask 077
mkdir -- "$evidence"
work=$(mktemp -d /tmp/supervm-seal.XXXXXXXX)
printf 'architecture=%s\nkernel=%s\npage_size=%s\n' \
  "$arch" "$(uname -r)" "$(getconf PAGESIZE)" >"$evidence/host.txt"
pid=
cleanup() {
  if [[ -n $pid ]]; then
    "$vmm" stop "$work/control.sock" >/dev/null 2>&1 || :
    kill -KILL "$pid" 2>/dev/null || :
    wait "$pid" 2>/dev/null || :
  fi
  rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

serial="$evidence/serial.log"
"$vmm" run --hypervisor kvm --disable-sandbox --suspended-vcpus -m 512 -c 2 \
  --serial type=stdout,console=true -s "$work/control.sock" -p "$cmdline" \
  "${arch_args[@]}" --private-ram-seal \
  --initrd "$fixture/initrd" "$fixture/kernel" >"$serial" 2>"$evidence/crosvm.log" &
pid=$!

deadline=$((SECONDS + 20))
until [[ -S $work/control.sock ]]; do
  if (( SECONDS >= deadline )) || ! kill -0 "$pid" 2>/dev/null; then
    echo "crosvm did not become ready. See $evidence/crosvm.log" >&2
    exit 1
  fi
  sleep .1
done

checker="$root/tests/sealed-smaps.awk"
cat "/proc/$pid/smaps" >"$evidence/before.smaps"
awk -v phase=preseal -v expected_writable_kib=0 -f "$checker" "$evidence/before.smaps"
"$vmm" resume "$work/control.sock"

deadline=$((SECONDS + 20))
until grep -Fq 'SuperVM seal fixture entered userspace' "$serial"; do
  if (( SECONDS >= deadline )) || ! kill -0 "$pid" 2>/dev/null; then
    echo "Fixture init did not run. See $serial" >&2
    exit 1
  fi
  sleep .1
done

cat "/proc/$pid/smaps" >"$evidence/after.smaps"
smaps="$evidence/after.smaps"
case ${SUPERVM_SEAL_VMAS:-named} in
  named) ;;
  unnamed-dontfork)
    "$py" "$root/tests/unnamed-seal-smaps.py" "$smaps" >"$evidence/projected.smaps"
    smaps="$evidence/projected.smaps"
    ;;
  *) echo 'invalid SUPERVM_SEAL_VMAS selection' >&2; exit 2 ;;
esac
grep -F 'SuperVM core text sealed by VMM' "$serial" >"$evidence/guest-seal.txt"
if [[ $arch == aarch64 ]]; then
  "$py" "$root/tests/arm64-seal-dtb.py" "$evidence/guest.dtb" "$serial" >"$evidence/geometry.txt"
fi
expected_kib=${SEALED_KIB:-}
if [[ -z $expected_kib ]]; then
  expected_kib=$("$py" - "$serial" <<'PYTHON'
from pathlib import Path
import re
import sys

ranges = re.findall(
    r"SuperVM sealed text GPA \[(0x[0-9a-f]+), (0x[0-9a-f]+)\)",
    Path(sys.argv[1]).read_text(errors="replace"),
    re.IGNORECASE,
)
assert ranges
print(sum(int(last, 16) - int(first, 16) for first, last in ranges) // 1024)
PYTHON
)
fi
grep -F 'boot-memory state=sealed (read-only, KSM-eligible=false)' "$evidence/crosvm.log"
awk -v expect_ksm=0 -v expected_sealed_kib="$expected_kib" -f "$checker" "$smaps"
printf 'PASS: %s fixture sealed guest-reported RAM and entered userspace (KSM off)\n' "$arch"
