"""A sealed guest using the real Snix endpoints."""

from __future__ import annotations

from collections.abc import Mapping, Sequence
from contextlib import ExitStack
import errno
import fcntl
import os
from pathlib import Path
import re
import secrets
import shutil
import socket
import struct
import sys
import tempfile
from textwrap import dedent

from lib.harness import Arg, Journey, Process, require


def sealed_guest(
    test: Journey, vmm: Path, snix: Path, fixture: Path, evidence: Path, dax: bool
) -> None:
    python = Path(sys.executable).resolve()
    require(
        python.is_relative_to("/nix/store"),
        "use a Nix-store Python interpreter for the guest fixture",
    )
    python_root = Path("/nix/store") / python.parts[3]
    evidence.mkdir()
    with tempfile.TemporaryDirectory(prefix="svm-fs.", dir="/tmp") as work, ExitStack() as stack:
        d = Path(work)

        def spawn(
            name: str,
            command: Sequence[Arg],
            env: Mapping[str, str] | None = None,
            serial: bool = False,
        ) -> Process:
            return stack.enter_context(
                test.service(
                    command,
                    env=env,
                    stdout_path=evidence / (f"{name}.serial" if serial else f"{name}.stdout"),
                    stderr_path=evidence / f"{name}.log",
                )
            )

        payload = d / "seal-probe"
        payload.write_text("sealed-guest-fs-test\n")
        root = test.run(["nix", "store", "add-file", payload]).decode().strip()
        for name in ("blobs", "chunks"):
            (d / name).mkdir()
        store = spawn(
            "store",
            [
                snix,
                "store",
                "daemon",
                "-l",
                d / "store.sock",
                "--blob-store-addr",
                f"objectstore+file:{d}/blobs",
                "--chunk-store-addr",
                f"objectstore+file:{d}/chunks",
                "--directory-service-addr",
                f"redb:{d}/dirs.redb",
                "--path-info-service-addr",
                f"redb:{d}/paths.redb",
            ],
        )
        store.ready((d / "store.sock").is_socket, timeout=30)
        env = dict(
            test.env,
            **{
                key: f"grpc+unix:{d}/store.sock"
                for key in (
                    "BLOB_STORE_ADDR",
                    "CHUNK_STORE_ADDR",
                    "DIRECTORY_SERVICE_ADDR",
                    "PATH_INFO_SERVICE_ADDR",
                )
            },
        )
        manifest = test.run(
            ["nix", "path-info", "--json", "--json-format", "1", "--recursive", root, python_root]
        )
        test.run(
            [snix, "store", "upload", "reference-graph", "-"], env=env, data=manifest, timeout=180
        )
        dax_cache: Path | None = None
        worker_args: list[Arg] = [
            snix,
            "store",
            "virtiofs",
            "--closure-root",
            root,
            "--closure-root",
            python_root,
            "--tag",
            "nixstore",
            "--ready-file",
            d / "ready",
        ]
        if dax:
            domain = f"fixture-{secrets.token_hex(8)}"
            dax_cache = Path(f"/dev/shm/supervm-{os.geteuid()}/domain-{domain}")
            stack.callback(shutil.rmtree, dax_cache, ignore_errors=True)
            worker_args += [
                "--dax-cache-domain",
                domain,
                "--dax-allow-unmarked",
                "--dax-window-size",
                str(128 * 1024 * 1024),
            ]
        else:
            worker_args += ["--no-dax"]
        worker = spawn("fs", [*worker_args, d / "fs.sock"], env)
        worker.ready((d / "ready").is_file, timeout=30)
        # One listener on a vsock port serves whichever guests dial it. Bind a
        # throwaway socket to learn a port that is free on this host.
        with socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM) as probe:
            probe.bind((socket.VMADDR_CID_ANY, socket.VMADDR_PORT_ANY))
            port = probe.getsockname()[1]
        metadata = spawn(
            "metadata",
            [
                snix,
                "supervm",
                "metadata",
                "-l",
                f"vsock:2:{port}",
                "--closure-root",
                root,
                "--ready-file",
                d / "metadata.ready",
            ],
            env,
        )
        metadata.ready((d / "metadata.ready").is_file, timeout=30)
        cid = free_cid()

        stage = d / "stage"
        stage.mkdir()
        (stage / "probe.py").write_text(
            dedent("""
    import mmap
    import socket
    import struct
    import sys

    # The Nix worker protocol greeting, sent to the host listener directly.
    with socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM) as host:
        host.settimeout(10)
        host.connect((socket.VMADDR_CID_HOST, int(sys.argv[1])))
        host.sendall(struct.pack("<Q", 0x6e697863))
        assert host.makefile("rb").read(8) == struct.pack("<Q", 0x6478696f)

    if len(sys.argv) > 2:
        with open(sys.argv[2], "rb") as source, mmap.mmap(source.fileno(), 0, access=mmap.ACCESS_READ) as mapped:
            assert mapped[:] == b"sealed-guest-fs-test\\n"
    """)
        )
        init = stage / "init"
        dax_mode = "always" if dax else "never"
        mmap_probe_arg = root if dax else ""
        init.write_text(f"""#!/bin/busybox sh
    set -eu
    /bin/busybox mount -t devtmpfs devtmpfs /dev
    exec >/dev/console 2>&1
    /bin/busybox mkdir -p /proc /nix/store
    /bin/busybox mount -t proc proc /proc
    /bin/busybox mount -t virtiofs -o ro,dax={dax_mode} nixstore /nix/store
    test "$(/bin/busybox cat {root})" = sealed-guest-fs-test
    {python} /probe.py {port} {mmap_probe_arg}
    # Unmounting sends FUSE_DESTROY, whose reply the kernel checks like any other.
    /bin/busybox umount /nix/store
    if /bin/busybox dmesg | /bin/busybox grep -q "virtio-fs: response too short"; then exit 1; fi
    printf '%s\n' SUPERVM_GUEST_FS_AND_METADATA_PASS
    while true; do /bin/busybox sleep 10; done
    """)
        init.chmod(0o755)
        archive = test.run(
            ["cpio", "--quiet", "-o", "-H", "newc"],
            data=b"init\nprobe.py\n",
            cwd=stage,
        )
        (d / "initrd").write_bytes((fixture / "initrd").read_bytes() + archive)
        vm_args: list[Arg] = [
            vmm,
            "run",
            "--hypervisor",
            "kvm",
            "--disable-sandbox",
            "-m",
            "512",
            "-c",
            "2",
            "--serial",
            "type=stdout,console=true",
            "-s",
            d / "vm.sock",
            "-p",
            "console=ttyS0 panic=-1",
            "--vhost-user",
            f"type=fs,socket={d}/fs.sock",
            "--private-ram-seal",
            "--vsock",
            str(cid),
        ]
        if dax:
            vm_args += ["--require-fs-shmem", d / "fs.sock"]
        vm = spawn("vmm", [*vm_args, "--initrd", d / "initrd", fixture / "kernel"], serial=True)
        serial = evidence / "vmm.serial"
        vm.ready(lambda: b"SUPERVM_GUEST_FS_AND_METADATA_PASS" in serial.read_bytes(), timeout=45)
        log = (evidence / "vmm.log").read_text()
        export = re.search(r"omitting [1-9][0-9]* descriptorless guest memory region", log)
        require(
            export is not None and 0 <= log.find("boot-memory state=protected") < export.start(),
            "guest RAM was exported before sealing completed",
        )
        require(worker.child.poll() is None, "virtio-fs worker exited during guest access")
        require(metadata.child.poll() is None, "metadata endpoint exited during guest access")
        backing: Path | None = None
        if dax_cache is not None:
            expected = payload.read_bytes()
            materialized = [
                file for file in dax_cache.glob("gen-*/*") if file.read_bytes() == expected
            ]
            require(
                len(materialized) == 1,
                "guest mmap did not materialize the expected host DAX backing file",
            )
            backing = materialized[0]
            # Linux keeps a virtio-fs mapping past the unmount, so the VMM still has it.
            require(is_in_use(backing), "a VMM's mapping does not mark its backing file as in use")

        # The listener belongs to the host, not to this guest: it outlives the
        # VM and stops when its operator says so.
        vm.child.kill()
        vm.child.wait(timeout=10)
        if backing is not None:
            require(not is_in_use(backing), "a backing file stayed in use after its VMM exited")
        require(metadata.child.poll() is None, "metadata endpoint exited with a guest")
        metadata.child.terminate()
        require(metadata.child.wait(timeout=10) == 0, "metadata endpoint shutdown failed")


def is_in_use(backing: Path) -> bool:
    """Whether the DAX cache would keep this file: something holds its shared lock."""
    with backing.open("rb") as file:
        try:
            fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return True
    return False


def free_cid() -> int:
    """Ask the kernel for a guest CID nothing holds right now."""
    for cid in range(0x7F000000 | (os.getpid() & 0xFFFF), 0x7F010000):
        try:
            # Linux VHOST_VSOCK_SET_GUEST_CID, _IOW(0xaf, 0x60, __u64).
            with open("/dev/vhost-vsock", "r+b", buffering=0) as device:
                fcntl.ioctl(device, 0x4008AF60, struct.pack("=Q", cid))
        except OSError as error:
            if error.errno != errno.EADDRINUSE:
                raise
        else:
            return cid
    raise RuntimeError("could not find a free fixture CID")
