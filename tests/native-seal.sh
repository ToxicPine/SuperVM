#!/usr/bin/env bash
# Boot a disposable seal fixture. In KSM mode boot two copies together.
set -euo pipefail
root=$(cd "$(dirname -- "$0")/.." && pwd)
expect_ksm=0
seal_flag=--private-ram-seal
if [[ ${1:-} == --ksm ]]; then
  shift
  expect_ksm=1
  seal_flag=--private-ram-mergeable
fi
if [[ $# != 2 ]]; then
  echo "usage: $0 [--ksm] FIXTURE_DIR NEW_EVIDENCE_DIR (CROSVM defaults to crosvm)" >&2
  exit 2
fi
arch=$(uname -m)
if [[ $(uname -s) != Linux || ($arch != x86_64 && $arch != aarch64) || $(getconf PAGESIZE) != 4096 ]]; then
  echo 'native-seal requires x86_64 or ARM64 Linux with 4 KiB host pages' >&2
  exit 2
fi
if (( expect_ksm )) && [[ $(cat /sys/kernel/mm/ksm/run) != 1 ]]; then
  echo 'the KSM test requires an enabled host scanner' >&2
  exit 2
fi
if [[ $arch == aarch64 ]]; then
  command -v fdtget >/dev/null || { echo 'native-seal requires fdtget (dtc) on ARM64' >&2; exit 2; }
fi

fixture=$1 evidence=$2
py=${PYTHON:-python3}
"$py" "$root/tests/kvm-preflight.py"
vmm=$(command -v "${CROSVM:-crosvm}")
test -s "$fixture/kernel"
test -s "$fixture/initrd"
checker="$root/tests/sealed-smaps.awk"

umask 077
mkdir -- "$evidence"
work=$(mktemp -d /tmp/supervm-seal.XXXXXXXX)
pids=()
sockets=()
logs=()
cleanup() {
  for index in "${!pids[@]}"; do
    "$vmm" stop "${sockets[index]}" >/dev/null 2>&1 || :
    kill -KILL "${pids[index]}" 2>/dev/null || :
    wait "${pids[index]}" 2>/dev/null || :
  done
  rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
printf 'architecture=%s\nkernel=%s\npage_size=%s\nksm_mode=%s\n' \
  "$arch" "$(uname -r)" "$(getconf PAGESIZE)" "$expect_ksm" >"$evidence/host.txt"

start_vm() {
  local report=$1 socket=$2 pid deadline
  local arch_args=()
  if [[ $arch == aarch64 ]]; then
    arch_args=(--fdt-position end --dump-device-tree-blob "$report/guest.dtb")
  fi
  "$vmm" run --hypervisor kvm --disable-sandbox --suspended-vcpus -m 512 -c 2 \
    --serial type=stdout,console=true -s "$socket" -p 'console=ttyS0 panic=-1' \
    "${arch_args[@]}" "$seal_flag" --initrd "$fixture/initrd" "$fixture/kernel" \
    >"$report/serial.log" 2>"$report/crosvm.log" &
  pid=$!
  pids+=("$pid")
  sockets+=("$socket")
  logs+=("$report")
  deadline=$((SECONDS + 20))
  until [[ -S $socket ]]; do
    if (( SECONDS >= deadline )) || ! kill -0 "$pid" 2>/dev/null; then
      echo "crosvm did not become ready. See $report/crosvm.log" >&2
      exit 1
    fi
    sleep .1
  done
  cat "/proc/$pid/smaps" >"$report/before.smaps"
  awk -v phase=preseal -v expected_writable_kib=0 -f "$checker" "$report/before.smaps"
}

check_vm() {
  local report=$1 pid=$2 deadline expected_kib=${SEALED_KIB:-} smaps
  deadline=$((SECONDS + 20))
  until grep -Fq 'SuperVM seal fixture entered userspace' "$report/serial.log"; do
    if (( SECONDS >= deadline )) || ! kill -0 "$pid" 2>/dev/null; then
      echo "Fixture init did not run. See $report/serial.log" >&2
      exit 1
    fi
    sleep .1
  done
  grep -F 'SuperVM core text sealed by VMM' "$report/serial.log" >"$report/guest-seal.txt"
  if [[ $arch == aarch64 ]]; then
    "$py" "$root/tests/arm64-seal-dtb.py" "$report/guest.dtb" "$report/serial.log" >"$report/geometry.txt"
  fi
  if [[ -z $expected_kib ]]; then
    expected_kib=$("$py" - "$report/serial.log" <<'PYTHON'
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
  if (( expect_ksm )); then
    grep -F 'boot-memory state=sealed (read-only, KSM-eligible=true)' "$report/crosvm.log"
  else
    grep -F 'boot-memory state=sealed (read-only, KSM-eligible=false)' "$report/crosvm.log"
  fi

  deadline=$((SECONDS + 180))
  while true; do
    cat "/proc/$pid/smaps" >"$report/after.smaps"
    smaps="$report/after.smaps"
    case ${SUPERVM_SEAL_VMAS:-named} in
      named) ;;
      unnamed-dontfork)
        "$py" "$root/tests/unnamed-seal-smaps.py" "$smaps" >"$report/projected.smaps"
        smaps="$report/projected.smaps"
        ;;
      *) echo 'invalid SUPERVM_SEAL_VMAS selection' >&2; exit 2 ;;
    esac
    if awk -v expect_ksm="$expect_ksm" -v expected_sealed_kib="$expected_kib" \
      -f "$checker" "$smaps" >"$report/accounting.txt"; then
      cat "$report/accounting.txt"
      return
    fi
    if (( !expect_ksm || SECONDS >= deadline )); then
      cat "$report/accounting.txt" >&2
      exit 1
    fi
    sleep 2
  done
}

if (( expect_ksm )); then
  mkdir -- "$evidence/first" "$evidence/second"
  start_vm "$evidence/first" "$work/first.sock"
  start_vm "$evidence/second" "$work/second.sock"
else
  start_vm "$evidence" "$work/control.sock"
fi
for socket in "${sockets[@]}"; do "$vmm" resume "$socket"; done
for index in "${!pids[@]}"; do check_vm "${logs[index]}" "${pids[index]}"; done
printf 'PASS: %s fixture sealed guest-reported RAM and entered userspace (KSM mode %d)\n' "$arch" "$expect_ksm"
