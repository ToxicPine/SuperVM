#!/usr/bin/env python3
import runpy
import struct
import tempfile
from pathlib import Path

module = runpy.run_path(str(Path(__file__).resolve().parents[1] /
                            "nixos/kernel-image-ranges/arm64-fixture-map.py"))
fixture_map = module["fixture_map"]
page = module["PAGE"]
symbols = {"_text": 0x100000, "supervm_fixture_page": 0x102000}
base = 0x80000000

with tempfile.TemporaryDirectory() as temp:
    path = Path(temp) / "Image"
    image = bytearray(3 * page)
    struct.pack_into("<QQQ", image, 8, 0x80000, len(image), 2)
    image[56:60] = b"ARM\x64"
    image[2 * page:2 * page + 4] = module["MARKER"]
    path.write_bytes(image)
    assert fixture_map(path, symbols, base)["ranges"] == [
        {"guestPhysicalStart": 0x80082000, "length": page}
    ]

    def rejected(symbols, base):
        try:
            fixture_map(path, symbols, base)
        except ValueError:
            return
        raise AssertionError("invalid fixture accepted")

    rejected(symbols, base + page)
    rejected(symbols, 1 << 64)
    rejected({"_text": 0x100000, "supervm_fixture_page": 0x101000}, base)
    path.write_bytes(image[:-1])
    rejected(symbols, base)
    image[24] = 4  # 16 KiB guest Image
    path.write_bytes(image)
    rejected(symbols, base)
