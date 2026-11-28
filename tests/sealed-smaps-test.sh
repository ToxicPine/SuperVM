#!/usr/bin/env bash
set -euo pipefail
checker="$(dirname -- "$0")/sealed-smaps.awk"
sample() {
  printf '1000-2000 %s 00000000 00:00 0 [anon:crosvm_guest_private]\nKSM: %s kB\nVmFlags: rd %s\n' "$@"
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
