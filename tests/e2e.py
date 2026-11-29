#!/usr/bin/env python3
"""Run component journeys. Success is silent; diagnostics are JSON lines on stderr."""

from __future__ import annotations

import argparse
from collections.abc import Callable
import os
from pathlib import Path
import platform
import sys
from typing import Never

from lib.harness import Journey, ROOT, emit, journey, require
from lib.store import authorized_reads, import_and_publish, worker_lifecycle
from lib.vmm import sealed_guest


class Parser(argparse.ArgumentParser):
    def error(self, message: str) -> Never:
        emit("failure", journey="arguments", error_type="UsageError", message=message)
        self.exit(2)


def native_system() -> str:
    require(
        platform.system() == "Linux" and platform.machine() in ("x86_64", "aarch64"),
        "components requires native x86_64 or aarch64 Linux",
    )
    return platform.machine() + "-linux"


def build(test: Journey, system: str, name: str) -> Path:
    result = test.run(
        ["nix", "build", "--no-link", "--print-out-paths", f"path:{ROOT}#checks.{system}.{name}"],
        timeout=3600,
    )
    return Path(result.decode().strip())


def store_journeys(binary: Path, verbose: bool) -> None:
    flows: list[Callable[[Journey, Path], None]] = [import_and_publish, authorized_reads]
    if platform.system() == "Linux":
        flows.append(worker_lifecycle)
    for flow in flows:
        with journey(flow.__name__, verbose) as test:
            flow(test, binary)


def components(verbose: bool) -> None:
    with journey("build_and_evaluate", verbose) as test:
        system = native_system()
        test.comment(
            f"{system}, kernel {platform.release()}, host pages {os.sysconf('SC_PAGE_SIZE')} bytes"
        )
        test.run(
            ["nix", "eval", "--impure", "--json", "--file", ROOT / "tests/eval.nix"], timeout=300
        )
        vmm = build(test, system, "vmm")
        snix = build(test, system, "snix")
        test.run(
            [
                "nix",
                "build",
                "--no-link",
                *[
                    f"path:{ROOT}#checks.{system}.{name}"
                    for name in ("snix-castore-fs", "snix-store-cli", "snix-supervm-fs")
                ],
            ],
            timeout=3600,
        )
        test.comment(f"VMM {vmm}; Snix {snix}")
    store_journeys(snix / "bin/snix", verbose)


def main() -> int:
    parser = Parser(description=__doc__)
    parser.add_argument(
        "--verbose", action="store_true", help="emit JSON progress events on stderr"
    )
    commands = parser.add_subparsers(dest="command", required=True, parser_class=Parser)
    store = commands.add_parser("store", help="exercise an already built Snix binary")
    store.add_argument("snix", type=Path)
    commands.add_parser("components", help="build, evaluate, and exercise the two Linux components")
    guest = commands.add_parser(
        "guest", help="boot the x86 KVM fixture with Snix, sealing, and optional DAX"
    )
    guest.add_argument("--dax", action="store_true")
    guest.add_argument("vmm", type=Path)
    guest.add_argument("snix", type=Path)
    guest.add_argument("fixture", type=Path)
    guest.add_argument("evidence", type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    try:
        if args.command == "components":
            components(args.verbose)
        elif args.command == "store":
            store_journeys(args.snix.resolve(), args.verbose)
        else:
            with journey("sealed_guest", args.verbose) as test:
                require(
                    platform.system() == "Linux" and platform.machine() == "x86_64",
                    "this combined guest fixture requires native x86_64 Linux",
                )
                evidence: Path = args.evidence.resolve()
                test.comment(f"guest evidence will be retained in {evidence}")
                try:
                    sealed_guest(
                        test,
                        args.vmm.resolve(),
                        args.snix.resolve(),
                        args.fixture.resolve(),
                        evidence,
                        args.dax,
                    )
                except BaseException:
                    test.diagnostics.append({"evidence": str(evidence)})
                    raise
    except KeyboardInterrupt:
        return 130
    except Exception:
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
