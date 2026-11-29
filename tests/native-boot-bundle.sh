#!/usr/bin/env bash
# Build and check the actual inputs used by the manual x86 direct-boot recipe.
# Does not start a VM or alter the host's store services.
set -euo pipefail
cd "$(dirname -- "$0")/.."
if [[ $(uname -s) != Linux || $(uname -m) != x86_64 ]]; then
  echo 'native-boot-bundle: requires an x86_64 Linux build host' >&2
  exit 2
fi

bundle=$(nix build --no-link --print-out-paths .#guest-boot-artifacts-no-dax)
python3 - "$bundle" <<'PY'
import json
from pathlib import Path
import sys

bundle = Path(sys.argv[1])
boot = json.loads((bundle / "boot.json").read_text())
assert boot["version"] == 1
assert boot["architecture"] == "x86_64-linux"
assert boot["daxMode"] == "never"
assert boot["requiredHostPageBytes"] == boot["guestPageBytes"] == 4096
assert boot["daxAllocationBytes"] is None
assert boot["sealing"] == "x86-precomputed-ranges"
assert boot["virtiofsTag"]
assert not boot["storeOnDisk"]
[state] = boot["volumes"]
assert state["fsType"] == "ext4" and not state["readOnly"]
assert state["initialSizeMiB"] == 4096 and "image" not in state
for name in ("kernel", "base-initrd", "ranges.json"):
    assert (bundle / name).stat().st_size > 0, name
assert (bundle / "kernel").resolve().parent == (bundle / "ranges.json").resolve().parent
system = (bundle / "system").resolve()
assert (system / "init").is_file()
assert f"init={system}/init" in boot["kernelParams"]
cmdline = (bundle / "cmdline").read_text()
assert cmdline == "console=ttyS0 reboot=k panic=1 " + " ".join(boot["kernelParams"]) + "\n"
print(f"PASS: realized direct-boot bundle {bundle}")
PY
