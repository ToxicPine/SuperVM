#!/usr/bin/env bash
set -euo pipefail
snix_store=("${SNIX:-snix}" store)
if [[ -n ${SNIX_STORE:-} ]]; then
  snix_store=("$SNIX_STORE")
fi
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
digest="blake3-$(printf '%043d' 0 | tr '0' A)="
printf '{"version":1,"deny":["%s"]}\n' "$digest" >"$work/deny.json"

explain() {
  "${snix_store[@]}" dax-policy-explain "$digest" "$@"
}
[[ $(explain) == 'eligible=false reason=Unmarked' ]]
[[ $(explain --marked) == 'eligible=true reason=Declared' ]]
[[ $(explain --dax-allow-unmarked) == 'eligible=true reason=WholeStore' ]]
[[ $(explain --dax-allow-digest "$digest") == 'eligible=true reason=ExplicitAllow' ]]
[[ $(explain --marked --dax-allow-unmarked --dax-allow-digest "$digest" \
  --dax-policy-file "$work/deny.json") == 'eligible=false reason=ExplicitDeny' ]]
printf '{"version":2}\n' >"$work/invalid.json"
if explain --dax-policy-file "$work/invalid.json"; then
  echo 'unexpectedly accepted unsupported policy version' >&2
  exit 1
fi
