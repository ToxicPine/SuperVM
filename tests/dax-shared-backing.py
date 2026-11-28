#!/usr/bin/env python3
"""Assert that two crosvm maps snapshots share a read-only backing extent."""
import argparse
import os
from pathlib import Path
import stat


def mapped_bytes(snapshot, device, inode, start, end, absent):
    with snapshot.open() as source:
        for line in source:
            fields = line.split(maxsplit=5)
            if len(fields) < 5 or (not absent and fields[1] != "r--s"):
                continue
            major, minor = (int(part, 16) for part in fields[3].split(":"))
            if (major, minor) != device or int(fields[4]) != inode:
                continue
            first, last = (int(part, 16) for part in fields[0].split("-"))
            offset = int(fields[2], 16)
            if first >= last:
                continue
            limit = offset + last - first
            overlap = offset < end and start < limit
            covers = offset <= start and end <= limit
            if (absent and overlap) or (not absent and covers):
                return True
    return False


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--absent", action="store_true",
                        help="reject any overlap, regardless of mapping permissions")
    parser.add_argument("backing", type=Path)
    parser.add_argument("offset", type=int)
    parser.add_argument("length", type=int)
    parser.add_argument("maps", type=Path, nargs=2)
    args = parser.parse_args()
    metadata = args.backing.lstat()
    end = args.offset + args.length
    if not stat.S_ISREG(metadata.st_mode) or not 0 <= args.offset < end <= metadata.st_size:
        parser.error("extent must be inside a regular backing file")
    if args.maps[0].samefile(args.maps[1]):
        parser.error("provide two distinct snapshots")
    device = os.major(metadata.st_dev), os.minor(metadata.st_dev)
    for snapshot in args.maps:
        found = mapped_bytes(snapshot, device, metadata.st_ino, args.offset, end, args.absent)
        if args.absent and found:
            parser.error(f"{snapshot}: unexpected overlapping backing mapping")
        if not args.absent and not found:
            parser.error(f"{snapshot}: shared read-only backing extent not found")
    result = "unmapped" if args.absent else "shared"
    print(f"PASS: {result} backing device={device} inode={metadata.st_ino} "
          f"offset={args.offset} bytes={args.length}")


if __name__ == "__main__":
    main()
