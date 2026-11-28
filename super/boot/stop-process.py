#!/usr/bin/env python3
"""Stop a recorded Linux process without signaling a recycled numeric PID."""

import os
from pathlib import Path
from select import poll, POLLIN
import signal
import sys


def start_time(pid):
    # comm can contain spaces and parentheses; starttime is field 22.
    return Path(f"/proc/{pid}/stat").read_bytes().rsplit(b") ", 1)[1].split()[19]


def stop(pid, started):
    if pid <= 1:
        raise ValueError("refusing to stop a reserved PID")
    try:
        fd = os.pidfd_open(pid)
    except ProcessLookupError:
        return
    try:
        # Validate after acquiring the fd. If the numeric PID is reassigned
        # after this validation, signals still target only the opened process.
        if start_time(pid) != started:
            return
        events = poll()
        events.register(fd, POLLIN)
        signal.pidfd_send_signal(fd, signal.SIGTERM)
        if not events.poll(5000):
            signal.pidfd_send_signal(fd, signal.SIGKILL)
            if not events.poll(5000):
                raise TimeoutError(f"process {pid} did not exit after SIGKILL")
    except (FileNotFoundError, ProcessLookupError):
        pass
    finally:
        os.close(fd)


if __name__ == "__main__":
    stop(int(sys.argv[1]), sys.argv[2].encode("ascii"))
