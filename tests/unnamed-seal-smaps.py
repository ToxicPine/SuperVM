#!/usr/bin/env python3
"""Select private anonymous MADV_DONTFORK VMAs on a host without VMA names."""
import re
import sys

HEADER = re.compile(r"^[0-9a-f]+-[0-9a-f]+ ")
UNNAMED_PRIVATE = re.compile(r"^[0-9a-f]+-[0-9a-f]+ [r-][w-][x-]p 0+ 00:00 0$")
LABEL = "[anon:crosvm_guest_private]"


def emit(mapping, output):
    if not mapping:
        return 0
    header, *details = mapping
    if LABEL in header:
        raise ValueError("use the named-VMA check when private mappings have labels")
    if not UNNAMED_PRIVATE.fullmatch(header.rstrip()):
        return 0
    if not any(line.startswith("VmFlags:") and "dc" in line.split()[1:] for line in details):
        return 0
    output.write(f"{header.rstrip()} {LABEL}\n")
    output.writelines(details)
    return 1


def project(source, output):
    mapping = []
    count = 0
    for line in source:
        if HEADER.match(line):
            count += emit(mapping, output)
            mapping = []
        mapping.append(line)
    count += emit(mapping, output)
    if count == 0:
        raise ValueError("no unnamed private anonymous DONTFORK mappings")


if __name__ == "__main__":
    try:
        with open(sys.argv[1], encoding="utf-8") as source:
            project(source, sys.stdout)
    except (OSError, ValueError) as error:
        sys.exit(str(error))
