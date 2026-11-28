#!/usr/bin/env python3
"""Fault a bounded read-only extent and keep it mapped until stdin is released."""
import argparse
import mmap
import os
import stat
import sys


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("file")
    parser.add_argument("offset", type=int)
    parser.add_argument("length", type=int)
    args = parser.parse_args()
    if args.offset < 0 or args.offset % mmap.ALLOCATIONGRANULARITY:
        parser.error("offset must be nonnegative and page-aligned")
    if not 0 < args.length <= 64 * 1024 * 1024:
        parser.error("length must be between one byte and 64 MiB")

    fd = os.open(args.file, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or args.offset + args.length > info.st_size:
            parser.error("extent must fit inside a regular file")
        with mmap.mmap(fd, args.length, flags=mmap.MAP_SHARED,
                       prot=mmap.PROT_READ, offset=args.offset) as view:
            checksum = sum(view[index] for index in range(0, len(view), mmap.PAGESIZE))
            print(f"READY offset={args.offset} bytes={args.length} checksum={checksum}",
                  flush=True)
            sys.stdin.buffer.readline(1)
    finally:
        os.close(fd)


if __name__ == "__main__":
    main()
