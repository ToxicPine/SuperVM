#!/usr/bin/env python3
"""Boot the seal fixture against a disposable Snix virtio-fs store."""
import contextlib
import os
from pathlib import Path
import re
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
    manifest = sp.check_output(["nix", "path-info", "--json", "--json-format", "1", "--recursive", root])
    sp.run([snix, "store", "upload", "reference-graph", "-"], env=env, input=manifest, check=True, timeout=60)
    worker = spawn("fs", [snix, "store", "virtiofs", "--closure-root", root,
        "--tag", "nixstore", "--ready-file", d/"ready", d/"fs.sock"], env)
    wait_for((d/"ready").is_file, worker, "Snix virtio-fs worker")
    stage = d/"stage"
    stage.mkdir()
    init = stage/"init"
    init.write_text(f"""#!/bin/busybox sh
set -eu
/bin/busybox mount -t devtmpfs devtmpfs /dev
exec >/dev/console 2>&1
/bin/busybox mkdir -p /mnt
/bin/busybox mount -t virtiofs -o ro,dax=never nixstore /mnt
test "$(/bin/busybox cat /mnt/{Path(root).name})" = sealed-guest-fs-test
printf '%s\n' SUPERVM_GUEST_FS_PASS
while true; do /bin/busybox sleep 10; done
""")
    init.chmod(0o755)
    archive = sp.check_output(["cpio", "--quiet", "-o", "-H", "newc"], input=b"init\n", cwd=stage)
    (d/"initrd").write_bytes((fixture/"initrd").read_bytes() + archive)
    vm = spawn("vmm", [vmm, "run", "--hypervisor", "kvm", "--disable-sandbox",
        "-m", 512, "-c", 2, "--serial", "type=stdout,console=true",
        "-s", d/"vm.sock", "-p", "console=ttyS0 panic=-1",
        "--vhost-user", f"type=fs,socket={d}/fs.sock", "--private-ram-seal",
        "--initrd", d/"initrd", fixture/"kernel"], serial=True)
    serial = evidence/"vmm.serial"
    wait_for(lambda: b"SUPERVM_GUEST_FS_PASS" in serial.read_bytes(), vm, "guest virtio-fs read", 45)
    log = (evidence/"vmm.log").read_text()
    export = re.search(r"omitting [1-9][0-9]* descriptorless guest memory region", log)
    assert export and log.index("boot-memory state=protected") < export.start()
    assert worker.poll() is None
    print("PASS: the VMM protected the guest report before exporting writable RAM, and the guest read its scoped Snix file", flush=True)
