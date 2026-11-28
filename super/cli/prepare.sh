build_prepared_runner() {
  local profile_arg

  if [[ -n ${profile} ]]; then
    export SUPERVM_PROFILE_FLAKE_REF=${profile%%#*}
    export SUPERVM_PROFILE_ATTRIBUTE=${profile##*#}
    profile_arg="profile = {
      flakeRef = builtins.getEnv \"SUPERVM_PROFILE_FLAKE_REF\";
      attribute = builtins.getEnv \"SUPERVM_PROFILE_ATTRIBUTE\";
    };"
  else
    profile_arg=
  fi

  echo "supervm: building guest"
  rm -f "${temporary_runner_root}"
  export SUPERVM_UPPER_STORE_DIR=${upper_store_dir}
  export SUPERVM_LOWER_STORE_FS_SOCKET=${lower_store_fs_socket}
  export SUPERVM_DAX_MODE=${dax_mode}
  runner=$(nix build --impure \
    --out-link "${temporary_runner_root}" \
    --print-out-paths \
    --expr \
    "(builtins.getFlake \"${SUPERVM_FLAKE}\").lib.supervm.mkRunner {
       upperStoreDir = builtins.getEnv \"SUPERVM_UPPER_STORE_DIR\";
       lowerStoreFsSocket = builtins.getEnv \"SUPERVM_LOWER_STORE_FS_SOCKET\";
       system = \"${SUPERVM_SYSTEM}\";
       daxMode = builtins.getEnv \"SUPERVM_DAX_MODE\";
       ${profile_arg}
     }")
  system=$(readlink -f "${runner}/share/microvm/system")
}

ensure_system_ingested() {
  local closure_id
  local closure_marker

  closure_id=$(printf '%s' "${system}" | sha256sum)
  closure_id=${closure_id%% *}
  closure_marker="${imported_closures_dir}/${closure_id}.closure"
  if [[ -r ${closure_marker} && $(<"${closure_marker}") == "${system}" ]]; then
    echo "supervm: system closure is already in the shared store"
  else
    echo "supervm: ingesting system closure"
    nix path-info --json --json-format 1 --recursive "${system}" |
      snix store upload reference-graph - >/dev/null || fail "could not ingest the prepared system closure"
    pending_closure_marker="${closure_marker}.tmp.$$"
    printf '%s\n' "${system}" >"${pending_closure_marker}"
  fi

  # Publish ingestion and update index coverage under the same service lock.
  # Otherwise a concurrent index scan can miss the paths but list the marker.
  flock 8
  if [[ -n ${pending_closure_marker} ]]; then
    : >"${metadata_index_dirty}"
    mv -f "${pending_closure_marker}" "${closure_marker}"
    pending_closure_marker=
  fi
  flock -u 8
}

run_prepare() {
  build_prepared_runner
  start_shared_services
  ensure_system_ingested

  # The GC root is also the preparation record. Publish it only after the
  # exact runner's system closure has reached the shared store.
  mv -Tf "${temporary_runner_root}" "${prepared_runner_root}"
  echo "supervm: prepared ${system}"
}
