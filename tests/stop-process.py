"""Validate that process records cannot signal a PID with a different identity."""
import importlib.util
import os
from pathlib import Path
import signal
import subprocess
import sys

if sys.platform != "linux" or not hasattr(os, "pidfd_open"):
    print("SKIP: Linux pidfds required")
    sys.exit(77)

helper = Path(__file__).resolve().parents[1] / "super/boot/stop-process.py"
spec = importlib.util.spec_from_file_location("stop_process", helper)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
with subprocess.Popen(["sleep", "30"]) as child:
    try:
        started = module.start_time(child.pid)
        module.stop(child.pid, b"0" + started)
        assert child.poll() is None
        module.stop(child.pid, started)
        assert child.wait(timeout=1) == -signal.SIGTERM
        module.stop(child.pid, started)
    finally:
        if child.poll() is None:
            child.kill()
