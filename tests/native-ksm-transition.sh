#!/usr/bin/env bash
# Inspect an operator-owned x86_64 VM started with --suspended-vcpus
# and --private-ram-mergeable. Host KSM and a compatible peer must be ready.
set -euo pipefail
if [[ $# != 5 || ! $1 =~ ^[1-9][0-9]*$ || ! $3 =~ ^[1-9][0-9]*$ || ! $4 =~ ^[0-9]+$ ]]; then
  echo "usage: $0 PID SOCKET SEALED_KIB UNSELECTED_KIB NEW_EVIDENCE_DIR" >&2
  exit 2
fi
if [[ $(uname -sm) != 'Linux x86_64' || $(getconf PAGESIZE) != 4096 ]]; then
  echo 'native-ksm-transition requires x86_64 Linux with 4 KiB host pages' >&2
  exit 2
fi
if [[ $(cat /sys/kernel/mm/ksm/run) != 1 ]]; then
  echo 'native-ksm-transition requires an enabled KSM scanner' >&2
  exit 2
fi

pid=$1 socket=$2 sealed=$3 unselected=$4 evidence=$5
tests=$(dirname -- "$0")
checker="$tests/sealed-smaps.awk"
before=$((10#$sealed + 10#$unselected))
umask 077
mkdir -- "$evidence"
test -S "$socket"
{
  printf 'mode=ksm\npid=%s\n' "$pid"
  printf 'kernel=%s\npage_size=%s\n' "$(uname -r)" "$(getconf PAGESIZE)"
  printf 'expected_sealed_kib=%s\nexpected_unselected_kib=%s\n' "$sealed" "$unselected"
} >"$evidence/host.txt"

exec 9<"/proc/$pid/smaps"
cat <&9 >"$evidence/before.smaps"
awk -v phase=preseal -v expected_writable_kib="$before" -f "$checker" "$evidence/before.smaps"

# Open the second snapshot before resume to bind it to this VM instance.
exec 8<"/proc/$pid/smaps"
"${CROSVM:-crosvm}" resume "$socket"
echo 'Wait for the seal log and KSM convergence with a compatible peer, then press Enter.' >&2
IFS= read -r _
cat <&8 >"$evidence/after.smaps"
awk -v expect_ksm=1 -v expected_sealed_kib="$sealed" -v expected_writable_kib="$unselected" \
  -f "$checker" "$evidence/after.smaps"
"${PYTHON:-python3}" "$tests/sealed-vma-layout.py" "$evidence/before.smaps" "$evidence/after.smaps"
