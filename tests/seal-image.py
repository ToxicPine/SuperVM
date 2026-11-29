#!/usr/bin/env python3
"""Round-trip the common boot artifact trailer and reject malformed inputs."""
import importlib.util
import json
import tempfile
from pathlib import Path

source = Path(__file__).resolve().parents[1] / "nix/tooling/ksm-layout/image.py"
spec = importlib.util.spec_from_file_location("seal_image", source)
image = importlib.util.module_from_spec(spec)
spec.loader.exec_module(image)

layout = {"schemaVersion": 1, "pageSize": 4096,
          "ranges": [{"guestPhysicalStart": 0x1000000, "length": 4096}]}

with tempfile.TemporaryDirectory() as directory:
    path = Path(directory)
    plain, packed = path / "plain", path / "packed"
    for payload in (b"\x7fELF" + bytes(100), bytes(56) + b"ARM\x64" + bytes(4)):
        plain.write_bytes(payload)
        image.embed(plain, packed, layout)
        assert image.read(packed) == layout
        contents = packed.read_bytes()
        assert contents[:len(payload)] == payload
        length, magic = image.FOOTER.unpack(contents[-image.FOOTER.size:])
        assert magic == image.MAGIC
        assert json.loads(contents[len(payload):len(payload) + length]) == layout
        packed.unlink()

    for trailer in (b"", image.FOOTER.pack(0, image.MAGIC),
                    image.FOOTER.pack(image.MAX_LAYOUT + 1, image.MAGIC)):
        packed.write_bytes(b"x" + trailer)
        try:
            image.read(packed)
        except ValueError:
            pass
        else:
            raise AssertionError("accepted an invalid seal trailer")
