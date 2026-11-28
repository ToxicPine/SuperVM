#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "$0")/../super/cli/arguments.sh"

parse_arguments launch --dax-window=2097152 state
[[ $dax_window == 2097152 ]]
parse_arguments launch --dax-window=9223372036852678656 state
[[ $dax_window == 9223372036852678656 ]]

for size in 0 02097152 2097153 9223372036854775808 18446744073709551616 18446744073711648768; do
  if (parse_arguments launch --dax-window="$size" state) >/dev/null 2>&1; then
    echo "accepted invalid DAX window: $size" >&2
    exit 1
  fi
done
