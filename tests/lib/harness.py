"""Bounded diagnostics and owned processes for the end-to-end journeys."""

from __future__ import annotations

from collections.abc import Callable, Iterator, Mapping, Sequence
from contextlib import ExitStack, contextmanager
from dataclasses import dataclass, field
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import traceback
from typing import BinaryIO

Arg = str | Path
ROOT = Path(__file__).resolve().parents[2]
TAIL_BYTES = 16 * 1024


def require(condition: bool, message: str) -> None:
    if not condition:
        raise AssertionError(message)


def emit(event: str, **fields: object) -> None:
    print(json.dumps({"event": event, **fields}), file=sys.stderr, flush=True)


def tail(stream: BinaryIO) -> str:
    stream.flush()
    size = os.fstat(stream.fileno()).st_size
    return os.pread(stream.fileno(), TAIL_BYTES, max(0, size - TAIL_BYTES)).decode(errors="replace")


@dataclass
class Process:
    command: list[str]
    child: subprocess.Popen[bytes]
    stdout: BinaryIO
    stderr: BinaryIO

    def diagnostic(self) -> dict[str, object]:
        return {
            "command": self.command,
            "status": self.child.poll(),
            "stdout_tail": tail(self.stdout),
            "stderr_tail": tail(self.stderr),
        }

    def stop(self) -> None:
        # Each child owns a session, including subprocesses spawned by shell probes.
        try:
            os.killpg(self.child.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        try:
            self.child.wait(timeout=3)
        except subprocess.TimeoutExpired:
            os.killpg(self.child.pid, signal.SIGKILL)
            self.child.wait(timeout=3)
        finally:
            try:
                os.killpg(self.child.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

    def ready(self, predicate: Callable[[], bool], *, timeout: float = 10) -> None:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            require(self.child.poll() is None, "service exited before readiness")
            if predicate():
                return
            time.sleep(0.02)
        raise TimeoutError(f"service readiness exceeded {timeout}s")


@dataclass
class Journey:
    name: str
    verbose: bool = False
    env: dict[str, str] = field(default_factory=lambda: dict(os.environ))
    diagnostics: list[dict[str, object]] = field(default_factory=list)
    last: dict[str, object] | None = None

    @contextmanager
    def service(
        self,
        command: Sequence[Arg],
        *,
        env: Mapping[str, str] | None = None,
        stdin: int = subprocess.DEVNULL,
        cwd: Path = ROOT,
        stdout_path: Path | None = None,
        stderr_path: Path | None = None,
    ) -> Iterator[Process]:
        argv = [str(arg) for arg in command]
        with ExitStack() as files:
            stdout = files.enter_context(
                stdout_path.open("w+b") if stdout_path else tempfile.TemporaryFile()
            )
            stderr = files.enter_context(
                stderr_path.open("w+b") if stderr_path else tempfile.TemporaryFile()
            )
            try:
                child = subprocess.Popen(
                    argv,
                    cwd=cwd,
                    env=self.env if env is None else env,
                    stdin=stdin,
                    stdout=stdout,
                    stderr=stderr,
                    start_new_session=True,
                )
            except OSError:
                self.diagnostics.append({"command": argv, "status": None})
                raise
            proc = Process(argv, child, stdout, stderr)
            try:
                yield proc
            except BaseException:
                self.diagnostics.append(proc.diagnostic())
                raise
            finally:
                proc.stop()
                if child.stdin is not None:
                    child.stdin.close()

    def run(
        self,
        command: Sequence[Arg],
        *,
        env: Mapping[str, str] | None = None,
        data: bytes | None = None,
        timeout: float = 30,
        cwd: Path = ROOT,
        error: str | None = None,
    ) -> bytes:
        """An expected rejection must fail and contain the requested diagnostic."""
        with self.service(
            command,
            env=env,
            cwd=cwd,
            stdin=subprocess.PIPE if data is not None else subprocess.DEVNULL,
        ) as proc:
            proc.child.communicate(input=data, timeout=timeout)
            self.last = proc.diagnostic()
            if error is None:
                require(proc.child.returncode == 0, "command failed")
            else:
                require(proc.child.returncode != 0, "command unexpectedly succeeded")
                require(error in tail(proc.stderr), f"missing expected rejection: {error}")
            proc.stdout.seek(0)
            return proc.stdout.read()

    def comment(self, message: str) -> None:
        if self.verbose:
            emit("comment", journey=self.name, message=message)


@contextmanager
def journey(name: str, verbose: bool = False) -> Iterator[Journey]:
    test = Journey(name, verbose)
    test.env["NIX_CONFIG"] = (
        test.env.get("NIX_CONFIG", "") + "\nextra-experimental-features = nix-command flakes"
    )
    test.env["PYTHON"] = sys.executable
    test.comment("starting")
    try:
        yield test
    except BaseException as error:
        if test.last is not None and test.last not in test.diagnostics:
            test.diagnostics.append(test.last)
        emit(
            "failure",
            journey=name,
            error_type=type(error).__name__,
            message=str(error),
            diagnostics=test.diagnostics,
            location=[
                {"file": frame.filename, "line": frame.lineno, "function": frame.name}
                for frame in traceback.extract_tb(error.__traceback__)
            ],
        )
        raise
    test.comment("completed")
