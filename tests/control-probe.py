#!/usr/bin/env python3
"""Black-box check against the packaged SuperVM Snix executable."""
import json
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import time


def send(stream, **message):
    body = json.dumps(message).encode()
    stream.sendall(struct.pack(">I", len(body)) + body)


def receive(stream):
    size, = struct.unpack(">I", stream.read(4))
    return json.loads(stream.read(size))


def exercise(binary, allowed_uid, authorized, crosvm=None, registry=None, expected="endpoint_failed"):
    with tempfile.TemporaryDirectory(prefix="svm-ctl-", dir="/tmp") as work:
        path = str(Path(work) / "control.sock")
        args = [binary, "nix-daemon", "--control-probe-socket", path, "--control-probe-uid", str(allowed_uid)]
        if registry is not None:
            config = Path(work) / "registry.json"
            config.write_text(json.dumps(registry))
            args += ["--control-probe-registry", str(config)]
        proc = subprocess.Popen(args)
        try:
            deadline = time.monotonic() + 5
            with socket.socket(socket.AF_UNIX) as connection:
                connection.settimeout(4)
                while True:
                    try:
                        connection.connect(path)
                        break
                    except (FileNotFoundError, ConnectionRefusedError):
                        if proc.poll() is not None or time.monotonic() >= deadline:
                            raise RuntimeError("control listener did not start") from None
                        time.sleep(0.02)

                with connection.makefile("rb") as stream:
                    if not authorized:
                        assert stream.read(1) == b"", "unauthorized connection remained open"
                        return
                    send(connection, op="hello", version=1)
                    assert receive(stream) == {"op": "hello", "version": 1}
                    send(connection, op="register", manifest_id="test", cid=3, instance_id="test")
                    assert receive(stream) == {"op": "error", "code": expected}
                    assert stream.read(1) == b"", "failed registration left connection open"
                    if crosvm:
                        subprocess.run(
                            [crosvm, "snix-control-probe", path], timeout=5, check=True
                        )
            if registry is None:
                with socket.socket(socket.AF_UNIX) as pending:
                    pending.settimeout(4)
                    pending.connect(path)
                    with pending.makefile("rb") as stream:
                        send(pending, op="hello", version=1)
                        assert receive(stream) == {"op": "hello", "version": 1}
                        proc.terminate()
                        assert stream.read(1) == b"", "pending registration survived shutdown"
                        assert proc.wait(timeout=1) == 0
        finally:
            if proc.poll() is None:
                proc.terminate()
            try:
                assert proc.wait(timeout=5) == 0, "control daemon did not shut down cleanly"
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
                raise
            assert not Path(path).exists(), "orderly shutdown leaked the control socket"


if __name__ == "__main__":
    for args, expected in [
        (["--help"], "nix-daemon"),
        (["store", "--help"], "upload"),
        (["store", "upload", "reference-graph", "--help"], "Usage:"),
        (["nix-daemon", "--help"], "--control-probe-socket"),
    ]:
        assert expected in subprocess.check_output([sys.argv[1], *args], text=True, timeout=5)
    with tempfile.TemporaryDirectory(prefix="svm-meta-", dir="/tmp") as work:
        path = Path(work) / "unscoped.sock"
        result = subprocess.run(
            [sys.argv[1], "nix-daemon", "-l", path],
            capture_output=True, text=True, timeout=5,
        )
        assert result.returncode == 2 and "--closure-root" in result.stderr, result.stderr
        assert not path.exists(), "unscoped metadata listener published a socket"
    exercise(sys.argv[1], os.getuid(), authorized=True, crosvm=next(iter(sys.argv[2:]), None))
    exercise(sys.argv[1], os.getuid() ^ 1, authorized=False)
    uid = os.getuid()
    manifest = {
        "version": 1, "launcher_uid": uid, "vm_id": "fixture",
        "trust_domain": "builds", "sharing_policy": "default", "dax_mode": "never",
        "roots": ["/nix/store/00000000000000000000000000000000-system"],
        "kernel_artifact": "kernel-v1",
    }
    def registry(**override):
        return [{"id": "test", "manifest": manifest | override}]
    exercise(sys.argv[1], uid, authorized=True, registry=[], expected="unknown_artifact")
    exercise(sys.argv[1], uid, authorized=True, registry=registry())
    exercise(sys.argv[1], uid, authorized=True, registry=registry(launcher_uid=uid ^ 1),
             expected="unknown_artifact")
    exercise(sys.argv[1], uid, authorized=True, registry=registry(roots=[]), expected="denied")
    print("PASS: live control hello, fail-closed registration, and wrong-UID disconnect")
