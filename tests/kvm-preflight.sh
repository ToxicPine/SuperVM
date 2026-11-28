#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname -- "$0")/.." && pwd)
source "$root/super/cli/launch.sh"
SUPERVM_CHECK_KVM="$root/super/boot/check-kvm.py"
load_prepared_runner() { :; }
check_boot_profile() { :; }
python3() { [[ $1 == "$SUPERVM_CHECK_KVM" ]]; return 1; }
start_shared_services() { echo 'started services before successful KVM preflight'; exit 42; }
status=0
(run_launch) || status=$?
[[ $status == 1 ]]
