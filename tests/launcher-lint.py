"""Lint the assembled launcher on hosts that cannot build the Linux package."""
from pathlib import Path
import re
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
nix = (root / "super/supervm.nix").read_text()
body = nix.split("  text = ''\n", 1)[1].split("\n  '';", 1)[0]
body = re.sub(r"^    source \$\{(\w+)\}$", r"source super/cli/\1.sh", body, flags=re.M)
body = re.sub(r"^(    readonly \w+=)\$\{[^}]+\}$", r"\1fixture", body, flags=re.M)
body = body.replace("''${", "${")
with tempfile.TemporaryDirectory() as tmp:
    script = Path(tmp) / "supervm"
    script.write_text("#!/usr/bin/env bash\nset -euo pipefail\n" + body + "\n")
    subprocess.run(
        ["shellcheck", "--enable=all", "--external-sources", str(script)],
        cwd=root, check=True,
    )
