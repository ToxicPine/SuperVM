#!/usr/bin/env python3
"""Verify the launch account can create a VM with read-only KVM memslots."""

import fcntl
import os
import sys

# Architecture-independent Linux KVM _IO requests and capability numbers,
# as generated in the pinned crosvm kvm_sys bindings for x86 and ARM64.
GET_API_VERSION = 0xAE00
CREATE_VM = 0xAE01
CHECK_EXTENSION = 0xAE03
CAP_NR_MEMSLOTS = 10
CAP_READONLY_MEM = 81


def check(path="/dev/kvm"):
    with open(path, "r+b", buffering=0) as kvm:
        version = fcntl.ioctl(kvm, GET_API_VERSION)
        if version != 12:
            raise ValueError(f"unexpected KVM API version {version}; expected 12")
        slots = fcntl.ioctl(kvm, CHECK_EXTENSION, CAP_NR_MEMSLOTS)
        if slots <= 0:
            raise ValueError("KVM did not report a positive memslot limit")
        if fcntl.ioctl(kvm, CHECK_EXTENSION, CAP_READONLY_MEM) <= 0:
            raise ValueError("KVM did not advertise read-only memslots")
        vm = fcntl.ioctl(kvm, CREATE_VM, 0)
        os.close(vm)
        return version, slots


if __name__ == "__main__":
    try:
        version, slots = check()
    except (OSError, ValueError) as error:
        sys.exit(f"supervm: KVM preflight failed: {error}")
    print(f"KVM API {version}: VM creation passed; read-only memory supported; {slots} memslots")
