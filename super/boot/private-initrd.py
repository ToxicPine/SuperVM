#!/usr/bin/env python3
"""Append a private metadata credential to a Linux initramfs."""

import argparse
import os
from pathlib import Path
import shutil


def entry(name, data, mode, inode):
    name = name.encode("ascii") + b"\0"
    fields = (inode, mode, 0, 0, 1, 0, len(data), 0, 0, 0, 0, len(name), 0)
    header = b"070701" + "".join(f"{field:08x}" for field in fields).encode()
    prefix = header + name
    return prefix + bytes(-len(prefix) % 4) + data + bytes(-len(data) % 4)


def append(base, output, credential):
    with base.open("rb") as source:
        fd = os.open(output, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        try:
            with os.fdopen(fd, "wb") as target:
                shutil.copyfileobj(source, target)
                target.write(bytes(-target.tell() % 4))
                target.write(entry("supervm-private", b"", 0o40700, 1))
                target.write(entry("supervm-private/metadata", credential, 0o100400, 2))
                target.write(entry("TRAILER!!!", b"", 0, 3))
        except BaseException:
            output.unlink()
            raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("base", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("token_file", type=Path)
    parser.add_argument("port", type=int)
    args = parser.parse_args()
    if not 1 <= args.port < 2**32 - 1:
        parser.error("invalid vsock port")
    with args.token_file.open("rb") as token_file:
        token = token_file.read(33)
    if len(token) != 32:
        parser.error("token must be exactly 32 bytes")
    append(args.base, args.output, args.port.to_bytes(4, "big") + token)


if __name__ == "__main__":
    main()
