#!/usr/bin/env bash
set -euo pipefail
fixture=$(mktemp)
trap 'rm -f "$fixture"' EXIT
printf abc >"$fixture"
tool="$(dirname -- "$0")/dax-hold-extent.py"
result=$("${PYTHON:-python3}" "$tool" "$fixture" 0 3 </dev/null)
test "$result" = 'READY offset=0 bytes=3 checksum=97'
for args in '0 4' '1 1' '0 0'; do
  if "${PYTHON:-python3}" "$tool" "$fixture" ${args} </dev/null; then
    echo "invalid extent accepted: $args" >&2
    exit 1
  fi
done
