#!/usr/bin/env python3
"""Check that sealing did not replace the private virtual address footprint."""
from pathlib import Path
import re
import sys

HEADER = re.compile(r"^([0-9a-f]+)-([0-9a-f]+) .* \[anon:crosvm_guest_private\]$")


def footprint(path):
    spans = []
    with Path(path).open() as source:
        for line in source:
            match = HEADER.fullmatch(line.rstrip("\n"))
            if not match:
                continue
            start, end = (int(value, 16) for value in match.groups())
            if start >= end or (spans and start < spans[-1][1]):
                raise ValueError(f"{path}: invalid private mapping order")
            if spans and start == spans[-1][1]:
                spans[-1] = (spans[-1][0], end)
            else:
                spans.append((start, end))
    if not spans:
        raise ValueError(f"{path}: no private mappings")
    return spans


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit("usage: sealed-vma-layout.py BEFORE.smaps AFTER.smaps")
    try:
        if footprint(sys.argv[1]) != footprint(sys.argv[2]):
            sys.exit("private virtual address footprint changed during sealing")
    except (OSError, ValueError) as error:
        sys.exit(str(error))
