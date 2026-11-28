#!/usr/bin/env bash
# Run against a fresh crosvm started with --suspended-vcpus.
# The supplied PID and socket must belong to the same operator-owned instance.
set -euo pipefail
if [[ $# != 5 || ! $1 =~ ^[1-9][0-9]*$ || ! $3 =~ ^[1-9][0-9]*$ || ! $4 =~ ^[0-9]+$ ]]; then
  echo "usage: $0 PID SOCKET SEALED_KIB UNSELECTED_KIB NEW_EVIDENCE_DIR" >&2
  exit 2
fi
if [[ $(uname -s) != Linux || $(uname -m) != x86_64 ]]; then
  echo 'native-seal-transition: requires x86_64 Linux' >&2
  exit 2
fi
pid=$1 socket=$2 sealed=$3 unselected=$4 evidence=$5
checker="$(dirname -- "$0")/sealed-smaps.awk"
# Avoid shell octal interpretation for sizes supplied as decimal.
before=$((10#$sealed + 10#$unselected))
umask 077
mkdir -- "$evidence"
test -S "$socket"
exec 9<"/proc/$pid/smaps"
cat <&9 >"$evidence/before.smaps"
awk -v phase=preseal -v expected_writable_kib="$before" -f "$checker" "$evidence/before.smaps"
# Open the post-resume snapshot before resuming, so a later PID reuse cannot
# change which process supplies the evidence.

exec 8<"/proc/$pid/smaps"
"${CROSVM:-crosvm}" resume "$socket"
echo 'Wait for crosvm to log boot-memory state=sealed, then press Enter.' >&2
IFS= read -r _
cat <&8 >"$evidence/after.smaps"
awk -v expect_ksm=0 -v expected_sealed_kib="$sealed" \
  -v expected_writable_kib="$unselected" -f "$checker" "$evidence/after.smaps"
"${PYTHON:-python3}" "$(dirname -- "$0")/sealed-vma-layout.py" \
  "$evidence/before.smaps" "$evidence/after.smaps"
