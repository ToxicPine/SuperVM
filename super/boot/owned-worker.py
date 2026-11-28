#!/usr/bin/env python3
"""Exec a Linux worker that must not outlive its launch supervisor."""

import ctypes
import os
import signal
import sys


def main():
    parent = int(sys.argv[1])
    if parent <= 1 or os.getppid() != parent:
        raise SystemExit("worker supervisor already exited")
    libc = ctypes.CDLL(None, use_errno=True)
    pr_set_pdeathsig = 1
    if libc.prctl(pr_set_pdeathsig, int(signal.SIGKILL), 0, 0, 0) != 0:
        raise OSError(ctypes.get_errno(), "PR_SET_PDEATHSIG failed")
    # Close the race between the first parent check and installing the signal.
    if os.getppid() != parent:
        raise SystemExit("worker supervisor exited during startup")
    os.execvp(sys.argv[2], sys.argv[2:])


if __name__ == "__main__":
    main()
