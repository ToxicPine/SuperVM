#!/usr/bin/env python3
"""Measure the host memory used by a number of idle SuperVM guests.

Each family of guests runs with its host services in one cgroup. Once that
cgroup's memory has settled it is the family's total, in which a page counts
once however many guests share it.

Standard output receives the measurements as one JSON object. Standard error
receives one JSON object per failure and is otherwise empty. README.md
describes the method and every field.
"""

from __future__ import annotations

import argparse
import errno
import fcntl
import json
import os
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import time
from collections.abc import Callable, Generator, Iterator
from contextlib import contextmanager
from dataclasses import dataclass, field
from enum import StrEnum
from functools import partial
from pathlib import Path
from typing import IO

MIB = 1 << 20

GUEST_VCPUS = 1
GUEST_LOGIN_PROMPT = b"login:"
GUEST_BOOT_TIMEOUT_SECONDS = 300.0
SERVICE_START_TIMEOUT_SECONDS = 120.0
MEMORY_SETTLE_TIMEOUT_SECONDS = 600.0

# Guests after the first boot in batches of this size. Between batches the
# benchmark checks that the host still has memory for the next one.
GUESTS_PER_BOOT_BATCH = max(1, (os.cpu_count() or 2) // 2)

FIRST_VSOCK_CID = 20000
FILE_CACHE_ROOT = Path(f"/dev/shm/supervm-{os.geteuid()}")

# The parts into which a cgroup's memory.stat divides its total.
CGROUP_MEMORY_KINDS = ("anon", "shmem", "file", "kernel")


class Fault(StrEnum):
    CGROUP_NOT_DELEGATED = "cgroup_not_delegated"
    DEVICE_INACCESSIBLE = "device_inaccessible"
    KSM_STOPPED = "ksm_stopped"
    TOOL_MISSING = "tool_missing"
    NOT_EXECUTABLE = "not_executable"
    CROSVM_MISSING = "crosvm_missing"
    BUNDLE_MISSING = "bundle_missing"
    BUNDLE_INVALID = "bundle_invalid"
    COMMAND_FAILED = "command_failed"
    PROCESS_EXITED = "process_exited"
    TIMED_OUT = "timed_out"
    NO_FREE_VSOCK_CID = "no_free_vsock_cid"
    OS_ERROR = "os_error"
    HOST_MEMORY_RESERVE_REACHED = "host_memory_reserve_reached"
    MEMORY_UNSETTLED = "memory_unsettled"


class BenchError(Exception):
    def __init__(self, fault: Fault, **details: str | float) -> None:
        super().__init__(fault)
        self.fault = fault
        self.details = details


class Role(StrEnum):
    """What a process in a family's cgroup is."""

    VMM = "vmm"
    FILE_ENDPOINT = "file_endpoint"
    METADATA_ENDPOINT = "metadata_endpoint"
    STORE_DAEMON = "store_daemon"
    OTHER = "other"


class Backing(StrEnum):
    """What backs a part of a process's memory."""

    ALL = "all"
    GUEST_RAM = "guest_ram"
    SEALED_KERNEL_TEXT = "sealed_kernel_text"
    SHARED_FILE_CACHE = "shared_file_cache"
    VMM_OWN = "vmm_own"
    FILE_ENDPOINT_OWN = "file_endpoint_own"


@dataclass(frozen=True)
class Family:
    name: str
    shares_files: bool  # guests map store files from one host cache
    merges_kernel_text: bool  # the host may merge the guests' sealed kernel text
    sees_whole_store: bool  # every store path and host metadata, or its own closure only
    # Unpatched crosvm boots the guest from a read-only image of its closure, and no
    # Snix process runs. Otherwise the guest runs on the crosvm SuperVM modifies.
    uses_stock_crosvm: bool = False


FAMILIES = {
    family.name: family
    for family in (
        Family("shared", shares_files=True, merges_kernel_text=True, sees_whole_store=True),
        Family("isolated", shares_files=True, merges_kernel_text=True, sees_whole_store=False),
        Family("unshared", shares_files=False, merges_kernel_text=False, sees_whole_store=True),
        Family(
            "stock",
            shares_files=False,
            merges_kernel_text=False,
            sees_whole_store=False,
            uses_stock_crosvm=True,
        ),
    )
}


class Options(argparse.Namespace):
    guests_per_family: int
    family: list[str]
    modified_crosvm: Path | None
    stock_crosvm: Path | None
    snix: Path
    bundle: list[tuple[str, Path]]
    metadata_port: int
    store_dir: Path
    guest_ram_mib: int
    page_reporting: bool
    host_reserve_mib: int
    settle_interval: float

    @property
    def families(self) -> list[Family]:
        return [FAMILIES[name] for name in self.family or FAMILIES]

    def crosvm_for(self, family: Family) -> Path:
        if family.uses_stock_crosvm:
            crosvm, option = self.stock_crosvm, "--stock-crosvm"
        else:
            crosvm, option = self.modified_crosvm, "--modified-crosvm"
        if crosvm is None:
            raise BenchError(Fault.CROSVM_MISSING, family=family.name, option=option)
        return crosvm

    def bundle_of(self, family: Family) -> Path:
        bundles = dict(self.bundle)
        if family.name not in bundles:
            raise BenchError(Fault.BUNDLE_MISSING, family=family.name)
        return bundles[family.name].resolve()


# --- The launch recipe. Everything that depends on the crosvm and Snix command
# --- lines is in this section. It follows "Run it" in the top-level README.


def store_daemon_command(options: Options, socket: Path) -> list[str]:
    store = options.store_dir.resolve()
    return [
        *(str(options.snix), "store", "daemon", "-l", str(socket)),
        *("--blob-store-addr", f"objectstore+file:{store}/blobs"),
        *("--chunk-store-addr", f"objectstore+file:{store}/chunks"),
        *("--directory-service-addr", f"redb:{store}/directories.redb"),
        *("--path-info-service-addr", f"redb:{store}/pathinfo.redb"),
    ]


def store_client_env(socket: Path) -> dict[str, str]:
    address = f"grpc+unix:{socket}"
    services = ("BLOB_STORE", "CHUNK_STORE", "DIRECTORY_SERVICE", "PATH_INFO_SERVICE")
    return dict(os.environ) | {f"{service}_ADDR": address for service in services}


def closure_roots(bundle: Path) -> list[str]:
    """The store paths a guest of this bundle reads: its system, and its own
    path database when the bundle carries one."""
    roots = [bundle / "system", bundle / "lower-store-state"]
    return [str(root.resolve()) for root in roots if root.exists()]


def boot_descriptor(bundle: Path) -> tuple[str, int]:
    """The bundle's virtio-fs tag and the size in bytes of its state disk."""
    try:
        descriptor: object = json.loads((bundle / "boot.json").read_text())
    except (OSError, ValueError):
        descriptor = None
    match descriptor:
        case {"virtiofsTag": str(tag), "volumes": [{"initialSizeMiB": int(size_mib)}, *_]}:
            return tag, size_mib * MIB
    raise BenchError(Fault.BUNDLE_INVALID, path=str(bundle))


def metadata_endpoint_command(options: Options, ready_file: Path) -> list[str]:
    address = f"vsock:2:{options.metadata_port}"
    return [
        *(str(options.snix), "supervm", "metadata", "-l", address),
        *("--whole-store", "--ready-file", str(ready_file)),
    ]


def file_endpoint_command(
    options: Options, family: Family, cache_domain: str, ready_file: Path, socket: Path
) -> list[str]:
    bundle = options.bundle_of(family)
    virtiofs_tag, _ = boot_descriptor(bundle)
    command = [str(options.snix), "store", "virtiofs", "--tag", virtiofs_tag]
    if family.sees_whole_store:
        command += ["--whole-store"]
    else:
        for root in closure_roots(bundle):
            command += ["--closure-root", root]
    if family.shares_files:
        command += ["--dax-allow-unmarked", "--dax-cache-domain", cache_domain]
    else:
        command += ["--no-dax"]
    return [*command, "--ready-file", str(ready_file), str(socket)]


def modified_crosvm_command(
    options: Options, family: Family, state_disk: Path, file_socket: Path, vsock_cid: int | None
) -> list[str]:
    bundle = options.bundle_of(family)
    command = [
        *(str(options.crosvm_for(family)), "run", "-m", str(options.guest_ram_mib)),
        *("-c", str(GUEST_VCPUS)),
        *("--serial", "type=stdout,console=true"),
        *("-p", (bundle / "cmdline").read_text().strip()),
        *("--block", f"{state_disk},ro=false,o_direct=false"),
        *("--vhost-user", f"type=fs,socket={file_socket}"),
        "--disable-sandbox",
        "--private-ram-mergeable" if family.merges_kernel_text else "--private-ram-seal",
    ]
    if family.shares_files:
        command += ["--require-fs-shmem", str(file_socket)]
    if vsock_cid is not None:
        command += ["--vsock", str(vsock_cid)]
    if options.page_reporting:
        command += ["--balloon-page-reporting"]
    return [*command, "--initrd", str(bundle / "base-initrd"), str(bundle / "kernel")]


def stock_crosvm_command(options: Options, family: Family) -> list[str]:
    """The guest's store is a read-only disk, and nothing is shared."""
    bundle = options.bundle_of(family)
    command = [
        *(str(options.crosvm_for(family)), "run", "-m", str(options.guest_ram_mib)),
        *("-c", str(GUEST_VCPUS)),
        *("--serial", "type=stdout,console=true"),
        *("-p", (bundle / "cmdline").read_text().strip()),
        *("--block", f"{bundle / 'store.img'},ro=true"),
        "--disable-sandbox",
    ]
    if options.page_reporting:
        command += ["--balloon-page-reporting"]
    return [*command, "--initrd", str(bundle / "base-initrd"), str(bundle / "kernel")]


def check_bundle(options: Options, family: Family) -> None:
    bundle = options.bundle_of(family)
    if not family.uses_stock_crosvm:
        boot_descriptor(bundle)
    elif not all((bundle / name).exists() for name in ("kernel", "cmdline", "store.img")):
        raise BenchError(Fault.BUNDLE_INVALID, path=str(bundle))


def role_of(command: list[str]) -> Role:
    match [Path(command[0]).name, *command[1:3]]:
        case ["crosvm", *_]:
            return Role.VMM
        case ["snix", "store", "virtiofs"]:
            return Role.FILE_ENDPOINT
        case ["snix", "supervm", "metadata"]:
            return Role.METADATA_ENDPOINT
        case ["snix", "store", "daemon"]:
            return Role.STORE_DAEMON
    return Role.OTHER


# --- Processes and waiting.


@dataclass(frozen=True)
class Process:
    role: Role
    log: Path
    popen: subprocess.Popen[bytes]

    def raise_if_exited(self) -> None:
        status = self.popen.poll()
        if status is not None:
            raise BenchError(Fault.PROCESS_EXITED, role=self.role, status=status, log=str(self.log))

    def has_logged(self, text: bytes) -> bool:
        return text in self.log.read_bytes()


def wait_until(
    ready: Callable[[], bool], process: Process, dependencies: list[Process], timeout: float
) -> None:
    """Wait for `process` to become ready, failing if it or a dependency exits first."""
    deadline = time.monotonic() + timeout
    while not ready():
        for needed in [process, *dependencies]:
            needed.raise_if_exited()
        if time.monotonic() > deadline:
            raise BenchError(
                Fault.TIMED_OUT, role=process.role, seconds=timeout, log=str(process.log)
            )
        time.sleep(0.1)


def run_logged(
    command: list[str], log: Path, stdin: bytes = b"", env: dict[str, str] | None = None
) -> bytes:
    """Run a command to completion and return its output. Its errors go to `log`."""
    with log.open("ab") as errors:
        done = subprocess.run(
            command, check=False, input=stdin, env=env, stdout=subprocess.PIPE, stderr=errors
        )
    if done.returncode != 0:
        tool = Path(command[0]).name
        raise BenchError(Fault.COMMAND_FAILED, command=tool, status=done.returncode, log=str(log))
    return done.stdout


def host_ksm_merged_pages() -> int:
    """Page mappings that KSM has pointed at a shared copy, over the whole host."""
    return int(Path("/sys/kernel/mm/ksm/pages_sharing").read_text())


def host_available_bytes() -> int:
    fields = (line.split() for line in Path("/proc/meminfo").read_text().splitlines())
    return next(int(kib) * 1024 for name, kib, *_ in fields if name == "MemAvailable:")


# --- Cgroups.


def errno_name(error: OSError) -> str:
    return errno.errorcode.get(error.errno or 0, str(error.errno))


def delegated_cgroup() -> Path:
    """The cgroup this process was started in, made ready to hold one cgroup per family."""
    own = Path("/proc/self/cgroup").read_text().strip().removeprefix("0::/")
    cgroup = Path("/sys/fs/cgroup") / own
    try:
        # A cgroup cannot both hold processes and hand controllers to its
        # children, so this process moves into a child of its own.
        (cgroup / "supervisor").mkdir()
        (cgroup / "supervisor" / "cgroup.procs").write_text(str(os.getpid()))
        (cgroup / "cgroup.subtree_control").write_text("+memory")
    except OSError as error:
        details = {"cgroup": str(cgroup), "errno": errno_name(error)}
        raise BenchError(Fault.CGROUP_NOT_DELEGATED, **details) from error
    return cgroup


@dataclass(frozen=True)
class Cgroup:
    path: Path

    def spawn(
        self,
        command: list[str],
        log: Path,
        env: dict[str, str] | None = None,
        inherited_fds: tuple[int, ...] = (),
    ) -> Process:
        # The shell joins the cgroup and then becomes the command.
        join = ["/bin/sh", "-c", 'echo $$ > "$0" && exec "$@"', str(self.path / "cgroup.procs")]
        with log.open("wb") as output:
            popen = subprocess.Popen(
                [*join, *command],
                stdin=subprocess.DEVNULL,
                stdout=output,
                stderr=subprocess.STDOUT,
                env=env,
                pass_fds=inherited_fds,
                start_new_session=True,
            )
        return Process(role_of(command), log, popen)

    def memory_bytes(self) -> int:
        return int((self.path / "memory.current").read_text())

    def memory_bytes_by_kind(self) -> dict[str, int]:
        lines = (self.path / "memory.stat").read_text().splitlines()
        stat = {kind: int(size) for kind, size in (line.split() for line in lines)}
        return {kind: stat[kind] for kind in CGROUP_MEMORY_KINDS}

    def settled_memory_bytes(self, interval: float, wait_for_ksm: bool) -> tuple[int, bool]:
        """Memory once three readings in a row, `interval` seconds apart, differ by
        under 1%, and whether that happened before the timeout. With `wait_for_ksm`
        the host's count of merged pages must hold as still, so that merging is over."""

        def reading() -> tuple[int, int]:
            samples = [self.memory_bytes()]
            for _ in range(4):
                time.sleep(1)
                samples.append(self.memory_bytes())
            merged_pages = host_ksm_merged_pages() if wait_for_ksm else 0
            return int(statistics.median(samples)), merged_pages

        def changed(before: int, after: int) -> bool:
            return abs(after - before) * 100 >= max(before, after, 1)

        previous, stable_readings = reading(), 0
        deadline = time.monotonic() + MEMORY_SETTLE_TIMEOUT_SECONDS
        while time.monotonic() < deadline:
            time.sleep(interval)
            current = reading()
            moved = any(changed(before, after) for before, after in zip(previous, current))
            stable_readings = 0 if moved else stable_readings + 1
            if stable_readings == 3:
                return current[0], True
            previous = current
        return previous[0], False

    def pids(self) -> list[int]:
        return [int(pid) for pid in (self.path / "cgroup.procs").read_text().split()]

    def wait_for_event(self, event: str) -> None:
        deadline = time.monotonic() + 30
        while event not in (self.path / "cgroup.events").read_text().splitlines():
            if time.monotonic() > deadline:
                raise BenchError(Fault.TIMED_OUT, cgroup=str(self.path), event=event)
            time.sleep(0.01)

    @contextmanager
    def frozen(self) -> Generator[None]:
        (self.path / "cgroup.freeze").write_text("1")
        try:
            self.wait_for_event("frozen 1")
            yield
        finally:
            (self.path / "cgroup.freeze").write_text("0")

    def kill_all(self) -> None:
        (self.path / "cgroup.kill").write_text("1")
        self.wait_for_event("populated 0")


# --- Which processes hold the memory.


@dataclass(frozen=True)
class Mapping:
    """One mapping in a process's /proc/PID/smaps."""

    permissions: str
    path: str
    flags: frozenset[str]
    pss_bytes: int
    ksm_bytes: int | None  # None where the kernel does not report it


def parse_smaps(smaps: str) -> Iterator[Mapping]:
    permissions = path = ""
    pss_bytes, ksm_bytes = 0, None
    for line in smaps.splitlines():
        key, *values = line.split(None, 5)
        if not key.endswith(":"):  # start-end permissions offset device inode [path]
            permissions, path = values[0], values[4] if len(values) > 4 else ""
            pss_bytes, ksm_bytes = 0, None
        elif key == "Pss:":
            pss_bytes = int(values[0]) * 1024
        elif key == "KSM:":
            ksm_bytes = int(values[0]) * 1024
        elif key == "VmFlags:":  # the last line of a mapping
            yield Mapping(permissions, path, frozenset(line.split()[1:]), pss_bytes, ksm_bytes)


def mapping_backing(role: Role, mapping: Mapping, file_cache: Path) -> Backing:
    is_guest_ram = mapping.path.startswith("/memfd:crosvm_guest")
    if role == Role.FILE_ENDPOINT:
        return Backing.GUEST_RAM if is_guest_ram else Backing.FILE_ENDPOINT_OWN
    if role != Role.VMM:
        return Backing.ALL
    if mapping.path.startswith(f"{file_cache}/"):
        return Backing.SHARED_FILE_CACHE
    # A host without names for anonymous mappings leaves sealed text unlabelled.
    # It is then the private mapping that is excluded from fork.
    is_private_anonymous = mapping.path == "" and mapping.permissions.endswith("p")
    if "crosvm_guest_private" in mapping.path or (is_private_anonymous and "dc" in mapping.flags):
        return Backing.SEALED_KERNEL_TEXT
    return Backing.GUEST_RAM if is_guest_ram else Backing.VMM_OWN


@dataclass(frozen=True)
class RoleMemory:
    role: Role
    backing: Backing
    process_count: int
    pss_bytes: int


def memory_by_role(cgroup: Cgroup, file_cache: Path) -> tuple[list[RoleMemory], int | None]:
    """Proportional memory by process role, and the memory backed by pages KSM merged."""
    pss_bytes: dict[tuple[Role, Backing], int] = {}
    process_counts: dict[Role, int] = {}
    ksm_bytes: int | None = None
    with cgroup.frozen():
        for pid in cgroup.pids():
            try:
                command = Path(f"/proc/{pid}/cmdline").read_bytes().decode().split("\0")
                smaps = Path(f"/proc/{pid}/smaps").read_text()
            except OSError:
                continue  # it exited before the freeze took hold
            role = role_of(command)
            process_counts[role] = process_counts.get(role, 0) + 1
            for mapping in parse_smaps(smaps):
                backing = mapping_backing(role, mapping, file_cache)
                pss_bytes[role, backing] = pss_bytes.get((role, backing), 0) + mapping.pss_bytes
                if mapping.ksm_bytes is not None:
                    ksm_bytes = (ksm_bytes or 0) + mapping.ksm_bytes
    by_role = [
        RoleMemory(role, backing, process_counts[role], size)
        for (role, backing), size in sorted(pss_bytes.items())
    ]
    return by_role, ksm_bytes


# --- One family.


@dataclass(frozen=True)
class Checkpoint:
    """A family's cgroup once its memory was read as settled."""

    guest_count: int
    total_bytes: int
    settled: bool
    bytes_by_kind: dict[str, int]


@dataclass(frozen=True)
class Measurement:
    with_one_guest: Checkpoint
    with_all_guests: Checkpoint
    first_boot_seconds: float
    by_role: list[RoleMemory]
    ksm_merged_bytes: int | None

    @property
    def settled(self) -> bool:
        return self.with_one_guest.settled and self.with_all_guests.settled

    def as_json(self) -> dict[str, object]:
        one, all_guests = self.with_one_guest, self.with_all_guests
        extra_guests = all_guests.guest_count - 1
        extra_bytes = all_guests.total_bytes - one.total_bytes
        return {
            "guests": all_guests.guest_count,
            "total_bytes": all_guests.total_bytes,
            "one_guest_bytes": one.total_bytes,
            "bytes_per_extra_guest": extra_bytes // extra_guests if extra_guests else None,
            "settled": self.settled,
            "first_boot_seconds": round(self.first_boot_seconds, 1),
            "cgroup_bytes": all_guests.bytes_by_kind,
            "ksm_merged_bytes": self.ksm_merged_bytes,
            "processes": [
                {
                    "role": memory.role,
                    "backing": memory.backing,
                    "count": memory.process_count,
                    "pss_bytes": memory.pss_bytes,
                }
                for memory in self.by_role
            ],
        }


@dataclass
class Fleet:
    """One family's guests and the host services they use, all in one cgroup."""

    options: Options
    family: Family
    cgroup: Cgroup
    work_dir: Path
    log_dir: Path
    cache_domain: str
    store_env: dict[str, str] = field(default_factory=dict)
    guests: list[Process] = field(default_factory=list)
    services: list[Process] = field(default_factory=list)
    vsock_cid_locks: list[IO[bytes]] = field(default_factory=list)

    def start_shared_services(self) -> None:
        if self.family.uses_stock_crosvm:
            return
        socket = self.work_dir / "store.sock"
        command = store_daemon_command(self.options, socket)
        store = self.cgroup.spawn(command, self.log_dir / "store-daemon.log")
        self.services.append(store)
        wait_until(socket.is_socket, store, [], SERVICE_START_TIMEOUT_SECONDS)
        self.store_env = store_client_env(socket)
        if self.family.sees_whole_store:
            ready_file = self.work_dir / "metadata.ready"
            command = metadata_endpoint_command(self.options, ready_file)
            log = self.log_dir / "metadata-endpoint.log"
            metadata = self.cgroup.spawn(command, log, self.store_env)
            self.services.append(metadata)
            wait_until(ready_file.exists, metadata, [store], SERVICE_START_TIMEOUT_SECONDS)

    def start_file_endpoint(self, guest_dir: Path, guest_number: int) -> Path:
        """Start a guest's file endpoint and return its socket once it is ready."""
        socket, ready_file = guest_dir / "fs.sock", guest_dir / "fs.ready"
        command = file_endpoint_command(
            self.options, self.family, self.cache_domain, ready_file, socket
        )
        log = self.log_dir / f"guest-{guest_number}.file-endpoint.log"
        endpoint = self.cgroup.spawn(command, log, self.store_env)
        wait_until(ready_file.exists, endpoint, self.services, SERVICE_START_TIMEOUT_SECONDS)
        self.services.append(endpoint)
        return socket

    def claim_vsock_cid(self) -> tuple[int, IO[bytes]]:
        """A CID that no cooperating launcher holds, locked as in the top-level README."""
        runtime_dir = Path(os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.geteuid()}"))
        for cid in range(FIRST_VSOCK_CID, FIRST_VSOCK_CID + 65536):
            lock = (runtime_dir / f"supervm-cid-{cid}.lock").open("wb")
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                lock.close()
                continue
            self.vsock_cid_locks.append(lock)
            return cid, lock
        raise BenchError(Fault.NO_FREE_VSOCK_CID)

    def start_guest_on_modified_crosvm(
        self, state_disk: Path, file_socket: Path, guest_number: int
    ) -> Process:
        command = partial(
            modified_crosvm_command, self.options, self.family, state_disk, file_socket
        )
        log = self.log_dir / f"guest-{guest_number}.serial.log"
        if not self.family.sees_whole_store:  # no host metadata, so no vsock device
            return self.cgroup.spawn(command(vsock_cid=None), log)
        cid, lock = self.claim_vsock_cid()
        # The VMM inherits the lock, so its claim on the CID lasts as long as it does.
        return self.cgroup.spawn(command(vsock_cid=cid), log, inherited_fds=(lock.fileno(),))

    def start_guest_on_stock_crosvm(self, guest_number: int) -> Process:
        log = self.log_dir / f"guest-{guest_number}.serial.log"
        return self.cgroup.spawn(stock_crosvm_command(self.options, self.family), log)

    def boot_guests(self, count: int) -> float:
        """Start `count` more guests. Returns the seconds they took to reach a login prompt."""
        launches: list[Callable[[], Process]] = []
        for guest_number in range(len(self.guests) + 1, len(self.guests) + count + 1):
            if self.family.uses_stock_crosvm:
                launches.append(partial(self.start_guest_on_stock_crosvm, guest_number))
                continue
            _, state_disk_bytes = boot_descriptor(self.options.bundle_of(self.family))
            guest_dir = self.work_dir / f"guest-{guest_number}"
            guest_dir.mkdir()
            state_disk = guest_dir / "state.img"
            with state_disk.open("wb") as disk:
                disk.truncate(state_disk_bytes)
            mkfs_log = self.log_dir / f"guest-{guest_number}.mkfs.log"
            run_logged(["mkfs.ext4", "-q", str(state_disk)], mkfs_log)
            file_socket = self.start_file_endpoint(guest_dir, guest_number)
            launches.append(
                partial(self.start_guest_on_modified_crosvm, state_disk, file_socket, guest_number)
            )

        started = time.monotonic()
        booting = [launch() for launch in launches]
        self.guests += booting
        for guest in booting:
            at_login_prompt = partial(guest.has_logged, GUEST_LOGIN_PROMPT)
            wait_until(at_login_prompt, guest, self.services, GUEST_BOOT_TIMEOUT_SECONDS)
        return time.monotonic() - started

    def checkpoint(self) -> Checkpoint:
        total_bytes, settled = self.cgroup.settled_memory_bytes(
            self.options.settle_interval, wait_for_ksm=self.family.merges_kernel_text
        )
        for process in [*self.guests, *self.services]:
            process.raise_if_exited()
        return Checkpoint(
            len(self.guests), total_bytes, settled, self.cgroup.memory_bytes_by_kind()
        )


def measure(options: Options, family: Family, cgroup: Cgroup, log_dir: Path) -> Measurement:
    cache_domain = f"bench-{os.getpid()}-{int(time.time())}-{family.name}"
    file_cache = FILE_CACHE_ROOT / f"domain-{cache_domain}"
    host_reserve_bytes = options.host_reserve_mib * MIB
    # Unix socket paths are short, so sockets get a short directory of their own.
    with tempfile.TemporaryDirectory(prefix="svb.", dir="/tmp") as work_dir:
        fleet = Fleet(options, family, cgroup, Path(work_dir), log_dir, cache_domain)
        try:
            fleet.start_shared_services()
            first_boot_seconds = fleet.boot_guests(1)
            with_one_guest = with_all_guests = fleet.checkpoint()
            while len(fleet.guests) < options.guests_per_family:
                # Assume that a further guest may cost what the first deployment did.
                spare_bytes = host_available_bytes() - host_reserve_bytes
                affordable_guests = spare_bytes // max(with_one_guest.total_bytes, 1)
                remaining_guests = options.guests_per_family - len(fleet.guests)
                batch = min(GUESTS_PER_BOOT_BATCH, remaining_guests, affordable_guests)
                if batch < 1:
                    break
                fleet.boot_guests(batch)
            if len(fleet.guests) > 1:
                with_all_guests = fleet.checkpoint()
            by_role, ksm_merged_bytes = memory_by_role(cgroup, file_cache)
            return Measurement(
                with_one_guest, with_all_guests, first_boot_seconds, by_role, ksm_merged_bytes
            )
        finally:
            cgroup.kill_all()
            shutil.rmtree(file_cache, ignore_errors=True)


# --- The whole run.


def check_host(options: Options) -> None:
    families = options.families
    devices = ["/dev/kvm"]
    if any(family.sees_whole_store for family in families):
        devices += ["/dev/vhost-vsock"]
    for device in devices:
        if not os.access(device, os.R_OK | os.W_OK):
            raise BenchError(Fault.DEVICE_INACCESSIBLE, path=device)
    ksm_switch = Path("/sys/kernel/mm/ksm/run")
    needs_ksm = any(family.merges_kernel_text for family in families)
    if needs_ksm and ksm_switch.read_text().strip() != "1":
        raise BenchError(Fault.KSM_STOPPED, path=str(ksm_switch))
    for tool in ("nix", "mkfs.ext4"):
        if shutil.which(tool) is None:
            raise BenchError(Fault.TOOL_MISSING, tool=tool)
    for program in sorted({options.snix, *map(options.crosvm_for, families)}):
        if not os.access(program, os.X_OK):
            raise BenchError(Fault.NOT_EXECUTABLE, path=str(program))
    for family in families:
        check_bundle(options, family)


def import_guests(options: Options, log: Path) -> None:
    """Copy every family's guest into the benchmark's store, before anything is measured."""
    for name in ("blobs", "chunks"):
        (options.store_dir / name).mkdir(parents=True, exist_ok=True)
    bundles = [
        options.bundle_of(family) for family in options.families if not family.uses_stock_crosvm
    ]
    if not bundles:
        return
    roots = sorted({root for bundle in bundles for root in closure_roots(bundle)})
    list_closure = ["nix", "--extra-experimental-features", "nix-command", "path-info"]
    list_closure += ["--json", "--json-format", "1", "--recursive", *roots]
    upload_closure = [str(options.snix), "store", "upload", "reference-graph", "-"]
    with tempfile.TemporaryDirectory(prefix="svb.", dir="/tmp") as work_dir:
        socket = Path(work_dir) / "store.sock"
        with log.open("wb") as output:
            command = store_daemon_command(options, socket)
            daemon = subprocess.Popen(command, stdout=output, stderr=output)
        try:
            store = Process(Role.STORE_DAEMON, log, daemon)
            wait_until(socket.is_socket, store, [], SERVICE_START_TIMEOUT_SECONDS)
            closure = run_logged(list_closure, log)
            run_logged(upload_closure, log, stdin=closure, env=store_client_env(socket))
        finally:
            daemon.terminate()
            daemon.wait()


EXPECTED_ERRORS = (BenchError, OSError)


@dataclass
class Failures:
    """Writes each failure to standard error as one JSON object, and counts them."""

    count: int = 0

    def report(self, error: BenchError | OSError, family: Family | None = None) -> None:
        if isinstance(error, OSError):
            error = BenchError(Fault.OS_ERROR, errno=errno_name(error), path=str(error.filename))
        self.count += 1
        about_family = {"family": family.name} if family else {}
        print(json.dumps({"error": error.fault, **about_family, **error.details}), file=sys.stderr)


def run(options: Options, log_dir: Path, failures: Failures) -> None:
    try:
        check_host(options)
        parent_cgroup = delegated_cgroup()
        import_guests(options, log_dir / "import.log")
    except EXPECTED_ERRORS as error:
        failures.report(error)
        return

    results: dict[str, object] = {}
    for family in options.families:
        family_cgroup = parent_cgroup / family.name
        family_log_dir = log_dir / family.name
        try:
            family_cgroup.mkdir()
            family_log_dir.mkdir()
            measurement = measure(options, family, Cgroup(family_cgroup), family_log_dir)
            family_cgroup.rmdir()
        except EXPECTED_ERRORS as error:
            failures.report(error, family)
            continue
        results[family.name] = measurement.as_json()
        if not measurement.settled:
            failures.report(BenchError(Fault.MEMORY_UNSETTLED), family)
        guest_count = measurement.with_all_guests.guest_count
        if guest_count < options.guests_per_family:
            failures.report(
                BenchError(Fault.HOST_MEMORY_RESERVE_REACHED, guests=guest_count), family
            )
    if results:
        print(json.dumps(results, indent=2))


def positive_int(text: str) -> int:
    value = int(text)
    if value < 1:
        raise ValueError
    return value


def family_bundle(text: str) -> tuple[str, Path]:
    name, _, path = text.partition("=")
    if name not in FAMILIES or not path:
        raise ValueError
    return name, Path(path)


def parse_options(argv: list[str]) -> Options:
    parser = argparse.ArgumentParser(description=(__doc__ or "").split("\n\n")[0])
    add = parser.add_argument
    add("guests_per_family", metavar="GUESTS", type=positive_int, help="guests in each family")
    add("--family", action="append", choices=list(FAMILIES), help="repeatable; default: all")
    add("--modified-crosvm", type=Path, help="crosvm with SuperVM's patches")
    add("--stock-crosvm", type=Path, help="crosvm without them, for the stock family")
    add("--snix", required=True, type=Path, help="snix executable")
    add("--bundle", action="append", default=[], type=family_bundle, metavar="FAMILY=PATH")
    add("--metadata-port", type=int, default=5731, help="host vsock port the bundles' guests use")
    cache_home = Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache"))
    add(
        "--store-dir", type=Path, default=cache_home / "supervm-bench", help="the benchmark's store"
    )
    add(
        "--guest-ram-mib",
        type=positive_int,
        default=512,
        help="the most RAM a guest can use; the host backs only what a guest has touched",
    )
    add(
        "--no-page-reporting",
        dest="page_reporting",
        action="store_false",
        help="guests keep the memory they free, and so does the host",
    )
    add("--host-reserve-mib", type=int, default=2048, help="host memory to leave available")
    add("--settle-interval", type=float, default=30, help="seconds between settling checks")
    return parser.parse_args(argv, namespace=Options())


def main(argv: list[str]) -> int:
    os.umask(0o077)
    options = parse_options(argv)
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    failures = Failures()
    # Process logs are worth keeping only when something failed. Failures name them.
    log_dir = Path(tempfile.mkdtemp(prefix="supervm-bench."))
    try:
        run(options, log_dir, failures)
    except KeyboardInterrupt:
        shutil.rmtree(log_dir)
        return 130
    if failures.count == 0 or not any(log_dir.iterdir()):
        shutil.rmtree(log_dir)
    return 1 if failures.count else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
