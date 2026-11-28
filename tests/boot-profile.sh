#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "$0")/../super/cli/launch.sh"
fail() { echo "$*" >&2; exit 1; }
warn_if_ksm_disabled() { :; }
getconf() { printf '%s\n' "$page_size"; }
page_size=4096 SUPERVM_SYSTEM=x86_64-linux dax_mode=inode check_boot_profile
if (page_size=16384 SUPERVM_SYSTEM=x86_64-linux dax_mode=inode check_boot_profile); then
  exit 1
fi
page_size=16384 SUPERVM_SYSTEM=aarch64-linux dax_mode=never check_boot_profile
if (page_size=4096 SUPERVM_SYSTEM=aarch64-linux dax_mode=inode check_boot_profile); then
  exit 1
fi
