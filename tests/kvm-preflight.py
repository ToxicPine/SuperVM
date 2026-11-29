#!/usr/bin/env python3
"""Check that the current launch account can open the Linux KVM API."""

import fcntl
import sys


def check(path="/dev/kvm"):
    # KVM_GET_API_VERSION: _IO(KVMIO, 0x00), on x86_64 and ARM64.
    with open(path, "r+b", buffering=0) as kvm:
        version = fcntl.ioctl(kvm, 0xAE00)
    if version != 12:
        raise ValueError(f"unexpected KVM API version {version}; expected 12")


if __name__ == "__main__":
    try:
        check()
    except (OSError, ValueError) as error:
        sys.exit(f"supervm: KVM preflight failed: {error}")
