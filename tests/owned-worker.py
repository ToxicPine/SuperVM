"""Check that killing a Linux launch supervisor terminates its worker."""
from pathlib import Path
import select
import subprocess
import sys

if not sys.platform.startswith("linux"):
    print("SKIP: Linux parent-death signal required")
    sys.exit(77)

wrapper = Path(__file__).resolve().parents[1] / "super/boot/owned-worker.py"
supervisor = subprocess.Popen(
    [sys.executable, "-c", """
import os, subprocess, sys
subprocess.run([sys.executable, sys.argv[1], str(os.getpid()), sys.executable,
                "-c", "import time; print('ready', flush=True); time.sleep(10)"])
""", str(wrapper)],
    stdout=subprocess.PIPE,
)
try:
    assert select.select([supervisor.stdout], [], [], 3)[0]
    assert supervisor.stdout.readline() == b"ready\n"
    supervisor.kill()
    supervisor.wait(timeout=3)
    # The worker inherited the write end. EOF proves that it closed promptly
    # rather than sleeping for the remainder of its ordinary lifetime.
    assert select.select([supervisor.stdout], [], [], 3)[0]
    assert supervisor.stdout.read(1) == b""
finally:
    if supervisor.poll() is None:
        supervisor.kill()
        supervisor.wait(timeout=3)
