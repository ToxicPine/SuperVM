#!/usr/bin/env bash
set -euo pipefail
root=$(dirname -- "$0")
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
"${PYTHON:-python3}" - "$work" <<'PY'
import os
from pathlib import Path
import sys

work = Path(sys.argv[1])
backing = work / "backing"
backing.write_bytes(bytes(8192))
s = backing.stat()
for name, va, perms, offset, inode in (
    ("a", "1000-2000", "r--s", "1000", s.st_ino),
    ("b", "a000-b000", "r--s", "1000", s.st_ino),
    ("private", "a000-b000", "r--p", "1000", s.st_ino),
    ("wrong-offset", "a000-b000", "r--s", "0000", s.st_ino),
    ("wrong-inode", "a000-b000", "r--s", "1000", s.st_ino + 1),
):
    (work / name).write_text(
        f"{va} {perms} {offset} {os.major(s.st_dev):x}:{os.minor(s.st_dev):x} {inode}\n"
    )
PY
check() {
  "${PYTHON:-python3}" "$root/dax-shared-backing.py" "$work/backing" 4096 4096 "$work/a" "$work/$1"
}
check b
for bad in a private wrong-offset wrong-inode; do
  if check "$bad"; then
    echo "unexpectedly accepted $bad" >&2
    exit 1
  fi
done

check_absent() {
  "${PYTHON:-python3}" "$root/dax-shared-backing.py" --absent \
    "$work/backing" "$1" "$2" "$work/wrong-offset" "$work/$3"
}
check_absent 4096 4096 wrong-inode
if check_absent 4096 4096 private; then
  echo 'absence check ignored an overlapping private mapping' >&2
  exit 1
fi
if check_absent 4095 2 wrong-inode; then
  echo 'absence check ignored a partial overlap' >&2
  exit 1
fi
