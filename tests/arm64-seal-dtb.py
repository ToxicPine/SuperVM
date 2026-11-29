#!/usr/bin/env python3
"""Check memory geometry in the DTB from the standalone ARM64 seal fixture."""
import re
import subprocess
import sys
from pathlib import Path

PAGE = 4096
RAM_BASE = 0x80000000
RAM_END = RAM_BASE + 512 * 1024**2
PLATFORM_END = RAM_END + 1024**3


def main(dtb, serial):
    def get(node, prop, kind="x"):
        return subprocess.check_output(
            ["fdtget", "-t", kind, dtb, node, prop], text=True
        ).strip()

    if any(get("/", prop) != "2" for prop in ("#address-cells", "#size-cells")):
        raise ValueError("unexpected root cell widths")
    if [int(cell, 16) for cell in get("/memory", "reg").split()] != [
        0, RAM_BASE, 0, RAM_END - RAM_BASE
    ]:
        raise ValueError("the split private slot must not fragment the guest RAM span")
    [address] = re.findall(
        r"SuperVM ARM64 fixture page sealed at (0x[0-9a-f]+)\s*$",
        Path(serial).read_text(), re.MULTILINE | re.IGNORECASE,
    )
    gpa = int(address, 16)
    if gpa % PAGE or not RAM_BASE <= gpa <= RAM_END - PAGE:
        raise ValueError("fixture page lies outside guest RAM")
    bootargs = get("/chosen", "bootargs", "s").split()
    [arg] = [arg for arg in bootargs if arg.startswith("supervm_seal_mmio=")]
    if not re.fullmatch(r"supervm_seal_mmio=0x[0-9a-f]+", arg):
        raise ValueError("invalid seal MMIO parameter")
    mmio = int(arg.split("=")[1], 16)
    if mmio % PAGE or not RAM_END <= mmio <= PLATFORM_END - PAGE:
        raise ValueError("seal aperture lies outside platform MMIO")
    print(f"RAM [{RAM_BASE:#x}, {RAM_END:#x}); private GPA {gpa:#x}; seal MMIO {mmio:#x}")


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as exc:
        sys.exit(f"ARM64 seal DTB: {exc}")
