#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
printf 'abc' >"$tmp/base"
printf '%032d' 1 >"$tmp/token"
"${PYTHON:-python3}" "$root/nix/tooling/private-initrd.py" "$tmp/base" "$tmp/initrd" "$tmp/token" 5000
"${PYTHON:-python3}" - "$tmp/initrd" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
assert path.stat().st_mode & 0o777 == 0o600
data = path.read_bytes()
assert data[:4] == b"abc\0"
offset = 4
for name, mode, contents in [
    (b"supervm-private", 0o40700, b""),
    (b"supervm-private/metadata", 0o100400, (5000).to_bytes(4, "big") + b"0" * 31 + b"1"),
    (b"TRAILER!!!", 0, b""),
]:
    assert data[offset:offset + 6] == b"070701"
    fields = [int(data[i:i + 8], 16) for i in range(offset + 6, offset + 110, 8)]
    assert (fields[1], fields[2], fields[3], fields[6]) == (mode, 0, 0, len(contents))
    offset += 110
    assert data[offset:offset + fields[11]] == name + b"\0"
    offset += fields[11]
    offset += -offset % 4
    assert data[offset:offset + len(contents)] == contents
    offset += len(contents)
    offset += -offset % 4
assert offset == len(data)
PY
if "${PYTHON:-python3}" "$root/nix/tooling/private-initrd.py" "$tmp/base" "$tmp/initrd" "$tmp/token" 5001 2>/dev/null; then
  echo 'credential image was replaced' >&2
  exit 1
fi
