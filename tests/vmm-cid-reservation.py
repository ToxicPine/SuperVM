#!/usr/bin/env python3
"""Check the standalone crosvm CID admission path without booting a VM."""
import fcntl
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def main(binary):
    with tempfile.TemporaryDirectory() as work:
        pool = Path(work)
        slot = pool / "1024"
        slot.touch()
        slot.chmod(0o444)
        (pool / "1026").symlink_to(slot)

        def reject(options, diagnostic):
            result = subprocess.run(
                [binary, "run", "--vsock-cid-pool", work, *options, "/dev/null"],
                capture_output=True, text=True, timeout=10,
            )
            if result.returncode == 0 or diagnostic not in result.stderr:
                raise AssertionError(
                    f"{options}: expected failure containing {diagnostic!r}; "
                    f"status={result.returncode}, stderr={result.stderr!r}"
                )

        reject([], "requires a built-in vsock device")
        reject(["--vsock", "2"], "protocol-reserved vsock CID")
        reject(["--vsock", "1025"], "open vsock CID reservation")
        reject(["--vsock", "1026"], "open vsock CID reservation")
        with slot.open("rb") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            reject(["--vsock", "1024"], "cannot exclusively reserve vsock CID 1024")
            # Closing the failed crosvm must not disturb the owner's lock.
            with slot.open("rb") as contender:
                try:
                    fcntl.flock(contender, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    pass
                else:
                    raise AssertionError("the original CID reservation was lost")
    print("PASS: standalone crosvm rejects invalid or unavailable CID reservations")


if __name__ == "__main__":
    main(os.fspath(Path(sys.argv[1]).resolve()))
