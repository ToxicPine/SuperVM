#!/usr/bin/env bash
# Run against a fresh crosvm started with --suspended-vcpus.
# The supplied PID and socket must belong to the same operator-owned instance.
set -euo pipefail
if [[ $# != 6 || ! $1 =~ ^[1-9][0-9]*$ || ! $3 =~ ^[1-9][0-9]*$ || ! $4 =~ ^[0-9]+$ ]]; then
  echo "usage: $0 PID SOCKET SEALED_KIB UNSELECTED_KIB NEW_EVIDENCE_DIR seal-only|ksm" >&2
  exit 2
fi
arch=$(uname -m)
if [[ $(uname -s) != Linux || ($arch != x86_64 && $arch != aarch64) ]]; then
  echo 'native-seal-transition: requires x86_64 or aarch64 Linux' >&2
  exit 2
fi
if [[ $arch == aarch64 ]]; then
  if [[ $6 != seal-only || $3 != 4 || $4 != 0 || $(getconf PAGESIZE) != 4096 ]]; then
    echo 'native-seal-transition: ARM64 requires a single 4 KiB slot and seal-only mode' >&2
    exit 2
  fi
  : "${ARM64_GUEST_LOG:?set to the fresh guest serial log}"
  : "${ARM64_PRIVATE_MAP:?set to the private map used to start crosvm}"
  test -f "$ARM64_GUEST_LOG"
  expected_gpa=$("${PYTHON:-python3}" - "$ARM64_PRIVATE_MAP" <<'MAP'
import json
import sys

with open(sys.argv[1]) as stream:
    document = json.load(stream)
[slot] = document["ranges"]
gpa = slot["guestPhysicalStart"]
if document["schemaVersion"] != 1 or document["pageSize"] != 4096 or (
    slot["length"] != 4096 or type(gpa) is not int or gpa <= 0 or gpa % 4096
):
    sys.exit("invalid ARM64 single-page map")
print(f"{gpa:x}")
MAP
)
  if grep -Fq 'SuperVM ARM64 fixture page sealed' "$ARM64_GUEST_LOG"; then
    echo 'native-seal-transition: guest log already contains seal evidence' >&2
    exit 2
  fi
fi
if [[ $arch == x86_64 && -n ${X86_GUEST_LOG:-} ]]; then
  [[ $6 == seal-only && -f $X86_GUEST_LOG ]]
  if grep -Fq 'SuperVM core text sealed by VMM' "$X86_GUEST_LOG"; then
    echo 'native-seal-transition: guest log already contains x86 seal evidence' >&2
    exit 2
  fi
fi
# An explicit lower-evidence mode for the storage-independent x86 fixture
# on a host lacking CONFIG_ANON_VMA_NAME. Never use this for KSM validation.
case ${SUPERVM_SEAL_VMAS:-named} in
  named) vmas=named ;;
  unnamed-dontfork)
    [[ $arch == x86_64 && $6 == seal-only && -n ${X86_GUEST_LOG:-} && $4 == 0 ]]
    vmas=unnamed-dontfork
    ;;
  *) echo 'invalid SUPERVM_SEAL_VMAS selection' >&2; exit 2 ;;
esac

pid=$1 socket=$2 sealed=$3 unselected=$4 evidence=$5
checker="$(dirname -- "$0")/sealed-smaps.awk"
case $6 in
  seal-only) expect_ksm=0 ;;
  ksm)
    expect_ksm=1
    if [[ $(cat /sys/kernel/mm/ksm/run) != 1 ]]; then
      echo 'native-seal-transition: KSM scanner must already be enabled' >&2
      exit 2
    fi
    ;;
  *) echo "unsupported verification mode: $6" >&2; exit 2 ;;
esac
# Avoid shell octal interpretation for sizes supplied as decimal.
before=$((10#$sealed + 10#$unselected))
umask 077
mkdir -- "$evidence"
test -S "$socket"
{
  printf 'mode=%s\npid=%s\narchitecture=%s\nvma_selection=%s\n' "$6" "$pid" "$arch" "$vmas"
  printf 'kernel=%s\npage_size=%s\n' "$(uname -r)" "$(getconf PAGESIZE)"
  printf 'expected_sealed_kib=%s\nexpected_unselected_kib=%s\n' "$sealed" "$unselected"
} >"$evidence/host.txt"
smaps_for_check() {
  if [[ $vmas == unnamed-dontfork ]]; then
    "${PYTHON:-python3}" "$(dirname -- "$0")/unnamed-seal-smaps.py" "$evidence/$1.smaps" \
      >"$evidence/$1.projected.smaps" || return
    printf '%s\n' "$evidence/$1.projected.smaps"
  else
    printf '%s\n' "$evidence/$1.smaps"
  fi
}
exec 9<"/proc/$pid/smaps"
cat <&9 >"$evidence/before.smaps"
before_check=$(smaps_for_check before)
awk -v phase=preseal -v expected_writable_kib="$before" -f "$checker" "$before_check"
# Open the post-resume snapshot before resuming, so a later PID reuse cannot
# change which process supplies the evidence.

exec 8<"/proc/$pid/smaps"
"${CROSVM:-crosvm}" resume "$socket"
if [[ $arch == aarch64 ]]; then
  deadline=$((SECONDS + 120))
  while ! grep -iE "SuperVM ARM64 fixture page sealed at 0x0*$expected_gpa[[:space:]]*$" "$ARM64_GUEST_LOG" >"$evidence/guest-seal.txt"; do
    if (( SECONDS >= deadline )) || ! kill -0 "$pid" 2>/dev/null; then
      echo 'native-seal-transition: guest did not confirm the expected ARM64 seal GPA' >&2
      exit 1
    fi
    sleep 1
  done
elif [[ -n ${X86_GUEST_LOG:-} ]]; then
  deadline=$((SECONDS + 120))
  until grep -F 'SuperVM core text sealed by VMM' "$X86_GUEST_LOG" >"$evidence/guest-seal.txt"; do
    if (( SECONDS >= deadline )) || ! kill -0 "$pid" 2>/dev/null; then
      echo 'native-seal-transition: guest did not confirm x86 seal' >&2
      exit 1
    fi
    sleep .1
  done
elif (( expect_ksm )); then
  echo 'Wait for the seal log and KSM convergence with a compatible peer, then press Enter.' >&2
else
  echo 'Wait for crosvm to log boot-memory state=sealed, then press Enter.' >&2
fi
if [[ $arch == x86_64 && -z ${X86_GUEST_LOG:-} ]]; then IFS= read -r _; fi
cat <&8 >"$evidence/after.smaps"
after_check=$(smaps_for_check after)
awk -v expect_ksm="$expect_ksm" -v expected_sealed_kib="$sealed" \
  -v expected_writable_kib="$unselected" -f "$checker" "$after_check"
"${PYTHON:-python3}" "$(dirname -- "$0")/sealed-vma-layout.py" \
  "$before_check" "$after_check"
