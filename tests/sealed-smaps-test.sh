#!/usr/bin/env bash
set -euo pipefail
checker="$(dirname -- "$0")/sealed-smaps.awk"
sample() {
  printf '1000-2000 %s 00000000 00:00 0 [anon:crosvm_guest_private]\nSize: 4 kB\nKSM: %s kB\nVmFlags: rd %s\n' "$@"
  printf '2000-3000 rw-p 00000000 00:00 0\nKSM: 12 kB\nVmFlags: rd wr mg\n'
}
sample r--p 4 mg | awk -f "$checker"
for case_id in writable unmerged ineligible; do
  case $case_id in
    writable) args=(rw-p 4 mg) ;;
    unmerged) args=(r--p 0 mg) ;;
    ineligible) args=(r--p 4 mr) ;;
  esac
  if sample "${args[@]}" | awk -f "$checker"; then
    echo "incorrectly accepted ${case_id}" >&2
    exit 1
  fi
done

subset() {
  sample r--p 4 mg
  printf '3000-4000 rw-p 00000000 00:00 0 [anon:crosvm_guest_private]\nSize: 4 kB\nKSM: %s kB\nVmFlags: rd wr %s\n' "$@"
}
subset 0 mr | awk -v expected_writable_kib=4 -v expected_sealed_kib=4 -f "$checker"
for args in '0 mg' '4 mr'; do
  if subset ${args} | awk -v expected_writable_kib=4 -f "$checker"; then
    echo "incorrectly accepted writable sharing ($args)" >&2
    exit 1
  fi
done
if subset 0 mr | awk -f "$checker"; then
  echo "incorrectly accepted unexpected writable footprint" >&2
  exit 1
fi

sample r--p 0 mr | awk -v expect_ksm=0 -v expected_sealed_kib=4 -f "$checker"
for case_id in eligible merged missing_accounting; do
  case $case_id in
    eligible) sample r--p 0 mg ;;
    merged) sample r--p 4 mr ;;
    missing_accounting) sample r--p 0 mr | sed '/^KSM:/d' ;;
  esac | {
    if awk -v expect_ksm=0 -f "$checker"; then
      echo "incorrectly accepted seal-only case: $case_id" >&2
      exit 1
    fi
  }
done

sample rw-p 0 mr | awk -v phase=preseal -v expected_writable_kib=4 -f "$checker"
for args in 'rw-p 0 mg' 'rw-p 4 mr' 'r--p 0 mr'; do
  if sample ${args} | awk -v phase=preseal -v expected_writable_kib=4 -f "$checker"; then
    echo "incorrectly accepted preseal case: $args" >&2
    exit 1
  fi
done
if sample rw-p 0 mr | awk -v phase=preseal -f "$checker"; then
  echo "preseal accepted an unspecified writable footprint" >&2
  exit 1
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
printf '1000-3000 rw-p 0 00:00 0 [anon:crosvm_guest_private]\n' >"$work/before"
printf '%s\n' \
  '1000-2000 r--p 0 00:00 0 [anon:crosvm_guest_private]' \
  '2000-3000 rw-p 0 00:00 0 [anon:crosvm_guest_private]' >"$work/after"
layout="$(dirname -- "$0")/sealed-vma-layout.py"
"${PYTHON:-python3}" "$layout" "$work/before" "$work/after"
printf '2000-4000 r--p 0 00:00 0 [anon:crosvm_guest_private]\n' >"$work/after"
if "${PYTHON:-python3}" "$layout" "$work/before" "$work/after"; then
  echo 'accepted a relocated private footprint of the same size' >&2
  exit 1
fi
