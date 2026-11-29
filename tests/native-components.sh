#!/usr/bin/env bash
# Build and smoke-test the two components on a native Linux builder.
# This deliberately does not use the prototype launcher or require KVM.
set -euo pipefail
cd "$(dirname -- "$0")/.."

if [[ $(uname -s) != Linux ]]; then
  echo 'native-components: run on an x86_64 or aarch64 Linux host' >&2
  exit 2
fi
case $(uname -m) in
  x86_64|aarch64) system=$(uname -m)-linux ;;
  *) echo 'native-components: unsupported architecture' >&2; exit 2 ;;
esac

export NIX_CONFIG="${NIX_CONFIG:-}"$'\nextra-experimental-features = nix-command flakes'

bash tests/crosvm-patch-stack.sh

printf 'host: %s\npage size: %s\n' "$(uname -a)" "$(getconf PAGESIZE)"
vmm=$(nix build --no-link --print-out-paths "path:./flakes/crosvm#packages.$system.crosvm-super")
store=$(nix build --no-link --print-out-paths "path:./flakes/snix#packages.$system.snix")
printf 'crosvm: %s\nSnix: %s\n' "$vmm" "$store"

python3 tests/vmm-cid-reservation.py "$vmm/bin/crosvm"
test "$(ls "$store/bin")" = snix
export PATH="$store/bin:$PATH"
python3 tests/control-probe.py "$store/bin/snix" "$vmm/bin/crosvm"
bash tests/scoped-store.sh "$store/bin/snix"
bash tests/upload-nar-verification.sh
bash tests/upload-signature-policy.sh
bash tests/offline-index.sh
bash tests/dax-policy.sh
bash tests/dax-cache-prune.sh
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
printf 'SuperVM native component fixture\n' >"$work/content"
root=$(nix --extra-experimental-features nix-command store add-path "$work/content")
bash tests/direct-sandbox-store.sh "$root"
