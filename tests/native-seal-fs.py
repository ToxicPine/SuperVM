#!/usr/bin/env python3
"""Boot the seal fixture with scoped Snix files and token-free metadata."""
import contextlib
import errno
import fcntl
import os
from pathlib import Path
import re
import signal
import struct
import shutil
import subprocess as sp
import sys
import tempfile
import time

if len(sys.argv) != 5:
    sys.exit(f"usage: {sys.argv[0]} CROSVM SNIX FIXTURE_DIR NEW_EVIDENCE_DIR")
vmm, snix, fixture, evidence = map(Path, sys.argv[1:])
evidence.mkdir()
os.umask(0o077)

def wait_for(check, proc, name, timeout=30):
    stop = time.monotonic() + timeout
    while time.monotonic() < stop:
        if check():
            return
        if proc.poll() is not None:
            raise RuntimeError(f"{name} exited with {proc.returncode}")
        time.sleep(0.1)
    raise TimeoutError(name)

def stop(proc):
    if proc.poll() is None:
        proc.terminate()
    try:
        proc.wait(timeout=3)
    except sp.TimeoutExpired:
        proc.kill()
        proc.wait()

def reserve_cid(cid):
    # Linux VHOST_VSOCK_SET_GUEST_CID, _IOW(0xaf, 0x60, __u64).
    with open("/dev/vhost-vsock", "r+b", buffering=0) as device:
        fcntl.ioctl(device, 0x4008AF60, struct.pack("=Q", cid))


python = Path(sys.executable).resolve()
if not python.is_relative_to("/nix/store"):
    sys.exit("run this fixture with a Nix-store Python interpreter")
python_root = Path("/nix/store") / python.parts[3]
source = Path(__file__).resolve().parents[1]

with tempfile.TemporaryDirectory(prefix="svm-fs.", dir="/tmp") as work, contextlib.ExitStack() as stack:
    d = Path(work)
    def spawn(name, args, env=None, serial=False):
        log = stack.enter_context((evidence / f"{name}.log").open("wb"))
        stdout = stack.enter_context((evidence / f"{name}.serial").open("wb")) if serial else log
        proc = sp.Popen(list(map(str, args)), stdin=sp.DEVNULL, stdout=stdout, stderr=log, env=env)
        stack.callback(stop, proc)
        return proc

    payload = d / "seal-probe"
    payload.write_text("sealed-guest-fs-test\n")
    root = sp.check_output(["nix", "store", "add-file", payload], text=True).strip()
    for name in ("blobs", "chunks"):
        (d / name).mkdir()
    store = spawn("store", [snix, "store", "daemon", "-l", d/"store.sock",
        "--blob-store-addr", f"objectstore+file:{d}/blobs",
        "--chunk-store-addr", f"objectstore+file:{d}/chunks",
        "--directory-service-addr", f"redb:{d}/dirs.redb",
        "--path-info-service-addr", f"redb:{d}/paths.redb"])
    wait_for((d/"store.sock").is_socket, store, "Snix storage socket")
    env = dict(os.environ, **{key: f"grpc+unix:{d}/store.sock" for key in (
        "BLOB_STORE_ADDR", "CHUNK_STORE_ADDR", "DIRECTORY_SERVICE_ADDR", "PATH_INFO_SERVICE_ADDR")})
    manifest = sp.check_output(["nix", "path-info", "--json", "--json-format", "1", "--recursive", root, python_root])
    sp.run([snix, "store", "upload", "reference-graph", "-"], env=env, input=manifest, check=True, timeout=180)
    worker = spawn("fs", [snix, "store", "virtiofs", "--closure-root", root,
        "--closure-root", python_root, "--tag", "nixstore", "--ready-file", d/"ready", d/"fs.sock"], env)
    wait_for((d/"ready").is_file, worker, "Snix virtio-fs worker")
    metadata = spawn("metadata", [
        snix, "nix-daemon", "--vm-socket", d/"metadata.sock", "--closure-root", root,
    ], env)
    wait_for((d/"metadata.sock").is_socket, metadata, "Snix VM attachment socket")
    # Find a free CID by asking the kernel. The production VMM does its own
    # exclusive reservation, so a collision after this probe fails safely.
    for cid in range(0x7f000000 | (os.getpid() & 0xffff), 0x7f010000):
        try:
            reserve_cid(cid)
        except OSError as error:
            if error.errno != errno.EADDRINUSE:
                raise
        else:
            break
    else:
        raise RuntimeError("could not find a free fixture CID")

    stage = d/"stage"
    stage.mkdir()
    shutil.copyfile(source/"guest/metadata-relay.py", stage/"metadata-relay.py")
    (stage/"probe.py").write_text("""
import socket
import struct
import subprocess
import sys

client, service = socket.socketpair()
with client, service, subprocess.Popen(
    [sys.executable, "/metadata-relay.py"], stdin=service,
) as relay:
    client.settimeout(10)
    client.sendall(struct.pack("<Q", 0x6e697863))
    assert client.makefile("rb").read(8) == struct.pack("<Q", 0x6478696f)
    client.shutdown(socket.SHUT_WR)
    assert relay.wait(timeout=10) == 0
""")
    init = stage/"init"
    init.write_text(f"""#!/bin/busybox sh
set -eu
/bin/busybox mount -t devtmpfs devtmpfs /dev
exec >/dev/console 2>&1
/bin/busybox mkdir -p /proc /nix/store
/bin/busybox mount -t proc proc /proc
/bin/busybox mount -t virtiofs -o ro,dax=never nixstore /nix/store
test "$(/bin/busybox cat {root})" = sealed-guest-fs-test
{python} /probe.py
printf '%s\n' SUPERVM_GUEST_FS_AND_METADATA_PASS
while true; do /bin/busybox sleep 10; done
""")
    init.chmod(0o755)
    archive = sp.check_output(["cpio", "--quiet", "-o", "-H", "newc"], input=b"init\nmetadata-relay.py\nprobe.py\n", cwd=stage)
    (d/"initrd").write_bytes((fixture/"initrd").read_bytes() + archive)
    vm = spawn("vmm", [vmm, "run", "--hypervisor", "kvm", "--disable-sandbox",
        "-m", 512, "-c", 2, "--serial", "type=stdout,console=true",
        "-s", d/"vm.sock", "-p", "console=ttyS0 panic=-1",
        "--vhost-user", f"type=fs,socket={d}/fs.sock", "--private-ram-seal",
        "--vsock", cid, "--snix-metadata-socket", d/"metadata.sock",
        "--initrd", d/"initrd", fixture/"kernel"], serial=True)
    serial = evidence/"vmm.serial"
    wait_for(lambda: b"SUPERVM_GUEST_FS_AND_METADATA_PASS" in serial.read_bytes(), vm, "guest file and metadata access", 45)
    log = (evidence/"vmm.log").read_text()
    export = re.search(r"omitting [1-9][0-9]* descriptorless guest memory region", log)
    assert export and log.index("boot-memory state=protected") < export.start()
    assert worker.poll() is None
    assert metadata.poll() is None

    # Pause Snix before crashing the VM, so there is certainly a stale
    # listener. Its descriptor must still prevent a fresh kernel binding.
    metadata.send_signal(signal.SIGSTOP)
    try:
        _, status = os.waitpid(metadata.pid, os.WUNTRACED)
        assert os.WIFSTOPPED(status)
        vm.kill()
        vm.wait(timeout=10)
        try:
            reserve_cid(cid)
        except OSError as error:
            assert error.errno == errno.EADDRINUSE
        else:
            raise AssertionError("CID reused while the previous Snix endpoint was live")
    finally:
        metadata.send_signal(signal.SIGCONT)
    assert metadata.wait(timeout=10) == 0
    reserve_cid(cid)
    print("PASS: sealed guest read its Snix file and spoke Nix over vsock")
    print("PASS: VMM crash kept the CID reserved until Snix closed the old endpoint")
