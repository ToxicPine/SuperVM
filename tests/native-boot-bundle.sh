#!/usr/bin/env bash
# Build and check the actual inputs for the native no-DAX direct-boot profile.
# Does not start a VM or alter the host's store services.
set -euo pipefail
cd "$(dirname -- "$0")/.."
if [[ $(uname -s) != Linux ]]; then
  echo 'native-boot-bundle: requires a native Linux build host' >&2
  exit 2
fi
bash tests/guest-kernel-patches.sh
case $(uname -m) in
  x86_64|aarch64) system=$(uname -m)-linux ;;
  *) echo 'native-boot-bundle: unsupported architecture' >&2; exit 2 ;;
esac
bundle=$(nix build --no-link --print-out-paths --impure --expr '
  let f = builtins.getFlake ("path:" + toString ./.);
  in f.lib.supervm.mkBootArtifacts { system = builtins.currentSystem; daxMode = "never"; }')
python3 - "$bundle" "$system" <<'PY'
import json
from pathlib import Path
import sys

bundle = Path(sys.argv[1])
boot = json.loads((bundle / "boot.json").read_text())
assert boot["version"] == 1
assert boot["architecture"] == sys.argv[2]
assert boot["daxMode"] == "never"
assert boot["guestPageBytes"] == 4096
assert boot["daxAllocationBytes"] is None
assert boot["virtiofsTag"]
assert not boot["storeOnDisk"]
[state] = boot["volumes"]
assert state["fsType"] == "ext4" and not state["readOnly"]
assert state["initialSizeMiB"] == 4096 and "image" not in state
for name in ("kernel", "base-initrd"):
    assert (bundle / name).stat().st_size > 0, name
assert not (bundle / "ranges.json").exists()
if sys.argv[2] == "x86_64-linux":
    import subprocess
    assert boot["requiredHostPageBytes"] == 4096
    assert boot["sealing"] == "embedded-layout-v1"
    layout = json.loads(subprocess.check_output(
        [sys.executable, "nixos/sealing/image.py", str(bundle / "kernel")]))
    assert layout["schemaVersion"] == 1 and layout["pageSize"] == 4096
    assert layout["ranges"]
else:
    assert boot["requiredHostPageBytes"] is None
    assert boot["sealing"] == "none"
system = (bundle / "system").resolve()
assert (system / "init").is_file()
assert f"init={system}/init" in boot["kernelParams"]
cmdline = (bundle / "cmdline").read_text()
assert cmdline == "console=ttyS0 reboot=k panic=1 " + " ".join(boot["kernelParams"]) + "\n"
print(f"PASS: realized direct-boot bundle {bundle}")
PY
