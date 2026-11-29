#!/usr/bin/env python3
"""Pack or inspect the host-only placement layout at the end of a boot kernel."""
import json
import shutil
import struct
import sys
from pathlib import Path

FOOTER = struct.Struct("<I8s")
MAGIC = b"SVMSEAL1"
MAX_LAYOUT = 64 * 1024


def embed(kernel, output, layout):
    data = json.dumps(layout, separators=(",", ":")).encode()
    if not 0 < len(data) <= MAX_LAYOUT:
        raise ValueError("invalid seal layout size")
    with Path(kernel).open("rb") as source, Path(output).open("xb") as out:
        shutil.copyfileobj(source, out)
        out.write(data)
        out.write(FOOTER.pack(len(data), MAGIC))


def read(kernel):
    with Path(kernel).open("rb") as source:
        size = source.seek(0, 2)
        if size < FOOTER.size:
            raise ValueError("missing seal layout")
        source.seek(-FOOTER.size, 2)
        count, magic = FOOTER.unpack(source.read(FOOTER.size))
        if magic != MAGIC or not 0 < count <= MAX_LAYOUT or size <= count + FOOTER.size:
            raise ValueError("invalid or missing seal layout")
        source.seek(-FOOTER.size - count, 2)
        return json.loads(source.read(count))


if __name__ == "__main__":
    if len(sys.argv) == 2:
        print(json.dumps(read(sys.argv[1]), indent=2))
    elif len(sys.argv) == 4:
        embed(sys.argv[1], sys.argv[2], json.loads(Path(sys.argv[3]).read_text()))
    else:
        sys.exit(f"usage: {sys.argv[0]} KERNEL [OUTPUT LAYOUT_JSON]")
