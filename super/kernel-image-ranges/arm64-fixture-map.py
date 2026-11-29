#!/usr/bin/env python3
"""Generate a private RAM map for the dedicated ARM64 seal-only fixture."""
import argparse
import json
import struct
import subprocess
from pathlib import Path

PAGE = 4096
MARKER = bytes((0x53, 0x56, 0x4D, 1))
MAX_GPA = (1 << 64) - 1


def fixture_map(image, symbols, payload_base):
    if payload_base < 0 or payload_base % (2 * 1024 * 1024):
        raise ValueError("expected a nonnegative 2 MiB-aligned payload base")
    with image.open("rb") as stream:
        header = stream.read(64)
        if len(header) != 64 or header[56:60] != b"ARM\x64":
            raise ValueError("expected an uncompressed ARM64 Image")
        text_offset, image_size, flags = struct.unpack_from("<QQQ", header, 8)
        if flags & 1 or (flags >> 1) & 3 != 1:
            raise ValueError("expected a little-endian, 4 KiB ARM64 Image")
        if not image_size:
            raise ValueError("legacy ARM64 Image headers are not supported")
        offset = symbols["supervm_fixture_page"] - symbols["_text"]
        gpa = payload_base + text_offset + offset
        if offset < 0 or offset % PAGE or offset + PAGE > image_size:
            raise ValueError("fixture symbol is outside the aligned Image span")
        if gpa % PAGE or gpa + PAGE > MAX_GPA:
            raise ValueError("fixture GPA is unaligned or overflows")
        stream.seek(offset)
        if stream.read(PAGE) != MARKER.ljust(PAGE, b"\0"):
            raise ValueError("Image does not contain the fixture page at the symbol offset")
    return {
        "schemaVersion": 1,
        "pageSize": PAGE,
        "ranges": [{"guestPhysicalStart": gpa, "length": PAGE}],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("image", type=Path)
    parser.add_argument("vmlinux", type=Path)
    parser.add_argument("--payload-base", type=lambda s: int(s, 0), required=True)
    parser.add_argument("--nm", default="nm", help="nm capable of reading the guest ELF")
    args = parser.parse_args()
    try:
        table = subprocess.check_output([args.nm, "--defined-only", str(args.vmlinux)], text=True)
        symbols = {}
        for line in table.splitlines():
            fields = line.split()
            if len(fields) != 3 or fields[2] not in {"_text", "supervm_fixture_page"}:
                continue
            address, kind, name = fields
            if name in symbols or kind.lower() != ("t" if name == "_text" else "r"):
                raise ValueError(f"duplicate or unexpected symbol type for {name}")
            symbols[name] = int(address, 16)
        result = fixture_map(args.image, symbols, args.payload_base)
    except (KeyError, ValueError, OSError, subprocess.CalledProcessError) as err:
        parser.error(str(err))
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
