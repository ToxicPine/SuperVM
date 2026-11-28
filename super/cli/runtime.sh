process_start_time() {
  local stat

  process_start_time_result=
  [[ -r /proc/${1}/stat ]] || return 0
  stat=$(<"/proc/${1}/stat")
  # Remove pid and the parenthesized command name, which may contain spaces.
  stat=${stat##*) }
  process_start_time_result=$(awk '{ print $20 }' <<<"${stat}")
}

process_matches() {
  local pid=$1
  local started=$2
  local needle=$3
  local current
  local cmdline

  process_matches_result=false
  process_start_time "${pid}"
  current=${process_start_time_result}
  [[ -n ${current} && ${current} == "${started}" ]] || return 0
  [[ -r /proc/${pid}/cmdline ]] || return 0
  cmdline=$(tr '\0' ' ' <"/proc/${pid}/cmdline")
  if [[ ${cmdline} == *"${needle}"* ]]; then
    process_matches_result=true
  fi
}

write_pid_file() {
  local name=$1
  local pid=$2
  local started
  local temporary

  process_start_time "${pid}"
  started=${process_start_time_result}
  [[ -n ${started} ]] ||
    fail "could not inspect newly started ${name} process ${pid}"
  temporary="${runtime_dir}/.${name}.pid.$$"
  printf '%s %s\n' "${pid}" "${started}" >"${temporary}"
  mv -f "${temporary}" "${runtime_dir}/${name}.pid"
}

service_healthy() {
  local name=$1
  local needle=$2
  local socket=$3
  local pid
  local started

  service_healthy_result=false
  [[ -r ${runtime_dir}/${name}.pid ]] || return 0
  read -r pid started <"${runtime_dir}/${name}.pid" || return 0
  [[ ${pid} =~ ^[1-9][0-9]*$ && ${started} =~ ^[0-9]+$ ]] || return 0
  process_matches "${pid}" "${started}" "${needle}"
  [[ ${process_matches_result} == true ]] || return 0
  if [[ -z ${socket} || -S ${socket} ]]; then
    service_healthy_result=true
  fi
}

stop_service() {
  local name=$1
  local socket=$2
  local pid=
  local started=
  if [[ -r ${runtime_dir}/${name}.pid ]]; then
    read -r pid started <"${runtime_dir}/${name}.pid" || true
  fi
  stop_recorded_process "$pid" "$started" || return 1
  rm -f "${runtime_dir}/${name}.pid"
  [[ -z ${socket} ]] || rm -f "${socket}"
}

wait_for_service() {
  local name=$1
  local needle=$2
  local socket=$3
  local attempt

  for ((attempt = 0; attempt < 600; attempt++)); do
    service_healthy "${name}" "${needle}" "${socket}"
    [[ ${service_healthy_result} == true ]] && return
    sleep 0.05
  done
  stop_service "${name}" "${socket}"
  fail "timed out starting shared ${name} service"
}

ensure_castore() {
  local identity="redb:${castore}/directories.redb"

  service_healthy store "${identity}" "${store_socket}"
  if [[ ${service_healthy_result} == true ]]; then
    return
  fi

  stop_service store "${store_socket}" || fail "could not stop the old store daemon"
  echo "supervm: starting shared castore daemon"
  # Immediate purging returns memory retained after boot bursts, and only
  # works on ordinary pages: a MADV_HUGEPAGE arena is exempted from purging
  # by mimalloc, so hugepages are declined. Worker threads stay
  # unrestricted: this daemon is shared, so throughput matters more than
  # one instance's thread cost.
  MIMALLOC_ALLOW_LARGE_OS_PAGES=0 MIMALLOC_PURGE_DELAY=0 \
    snix store daemon -l "${store_socket}" --unix-listen-unlink \
    --blob-store-addr "objectstore+file:${castore}/blobs" \
    --chunk-store-addr "objectstore+file:${castore}/chunks" \
    --directory-service-addr "redb:${castore}/directories.redb" \
    --path-info-service-addr "redb:${state_dir}/store/pathinfo.redb" \
    >"${runtime_dir}/store.log" 2>&1 7>&- 8>&- 9>&- &
  write_pid_file store "$!"
  wait_for_service store "${identity}" "${store_socket}"
}

select_metadata_index() {
  metadata_slot=
  if [[ -r $metadata_current ]]; then
    metadata_slot=$(<"$metadata_current")
  fi
  case $metadata_slot in
    0 | 1) ;;
    *) metadata_slot= ;;
  esac
  metadata_index="$metadata_dir/${metadata_slot:-unpublished}/index"
  metadata_index_closures="$metadata_dir/${metadata_slot:-unpublished}/closures"
}

# The service lock serializes publication and assignment to workers. A
# worker additionally holds a shared slot lock for the lifetime of its mmap.
build_metadata_index() (
  local slot target
  for slot in 0 1; do
    [[ $slot != "$metadata_slot" ]] || continue
    target="$metadata_dir/$slot"
    mkdir -p "$target" || return 1
    exec 4>"$target/lock"
    flock -n -x 4 || continue
    echo "supervm: building shared metadata index in slot $slot"
    rm -f "$target/index" "$target/closures" "$target"/index.tmp.* || return 1
    # Bash measures this limit in 1 KiB blocks (512 B in POSIX mode).
    # Bound each persisted index and coverage file before publishing.
    if ! (
      set +o posix
      ulimit -f 262144 || exit 1
      snix store index "$target/index" || exit 1
      find "$imported_closures_dir" -mindepth 1 -maxdepth 1 \
        -type f -name '*.closure' -printf '%f\n' | sort >"$target/closures"
    ); then
      rm -f "$target/index" "$target/closures" "$target"/index.tmp.*
      echo "supervm: index build failed (per-file limit: 256 MiB)" >&2
      return 1
    fi
    printf '%s\n' "$slot" >"$metadata_current.tmp" || return 1
    mv -f "$metadata_current.tmp" "$metadata_current" || return 1
    rm -f "$metadata_index_dirty" || return 1
    return 0
  done
  echo "supervm: metadata index generation limit reached; retry after an older VM exits" >&2
  return 2
)

metadata_index_covers_closure() {
  local closure_id=$1

  metadata_index_covers_closure_result=false
  [[ -s $metadata_index && -r $metadata_index_closures ]] || return 0
  if grep -Fxq "${closure_id}.closure" "$metadata_index_closures"; then
    metadata_index_covers_closure_result=true
  fi
}

ensure_metadata_index() {
  local status=0
  if [[ ! -s $metadata_index || -e $metadata_index_dirty ]]; then
    build_metadata_index || status=$?
    if [[ $status != 0 && $status != 2 ]]; then return "$status"; fi
    select_metadata_index
  fi
}

lease_valid() {
  local candidate=$1
  local pid
  local started
  local current

  lease_valid_result=false
  read -r pid started <"${candidate}" || return 0
  [[ ${pid} =~ ^[1-9][0-9]*$ && ${started} =~ ^[0-9]+$ ]] || return 0
  process_start_time "${pid}"
  current=${process_start_time_result}
  if [[ -n ${current} && ${current} == "${started}" ]]; then
    lease_valid_result=true
  fi
}

prune_leases() {
  local candidate

  for candidate in "${leases_dir}"/*; do
    [[ -e ${candidate} ]] || continue
    lease_valid "${candidate}"
    [[ ${lease_valid_result} == true ]] || rm -f "${candidate}"
  done
}

create_lease() {
  local started
  local temporary

  process_start_time "$$"
  started=${process_start_time_result}
  [[ -n ${started} ]] || fail "could not inspect the SuperVM process"
  temporary="${lease}.tmp.$$"
  printf '%s %s\n' "$$" "${started}" >"${temporary}"
  mv -f "${temporary}" "${lease}"
  lease_active=true
}

stop_shared_services_if_idle() {
  [[ ${SUPERVM_STORE_MODE:-local} != managed ]] || return 0
  local remaining

  prune_leases
  remaining=$(find "${leases_dir}" -mindepth 1 -maxdepth 1 -print -quit)
  [[ -z ${remaining} ]] || return 0
  echo "supervm: last operation out, stopping shared services"
  stop_service store "${store_socket}"
}

bind_runtime_state() {
  local active_state=
  local remaining
  local temporary
  local expected_state="${SUPERVM_STORE_MODE:-local}:${state_dir}"

  if [[ -r ${runtime_state_file} ]]; then
    active_state=$(<"${runtime_state_file}")
  fi
  if [[ -n ${active_state} && ${active_state} != "${expected_state}" ]]; then
    remaining=$(find "${leases_dir}" -mindepth 1 -maxdepth 1 -print -quit)
    [[ -z ${remaining} ]] ||
      fail "the shared runtime is active with a different store mode or XDG_STATE_HOME"
    stop_service store "$store_socket" || fail "could not stop the old local store daemon"
  fi
  if [[ ${active_state} != "${expected_state}" ]]; then
    rm -f "$metadata_current" "$metadata_index_dirty"
    find "${imported_closures_dir}" -mindepth 1 -maxdepth 1 \
      -type f -name '*.closure' -delete
    temporary="${runtime_state_file}.tmp.$$"
    printf '%s\n' "${expected_state}" >"${temporary}"
    mv -f "${temporary}" "${runtime_state_file}"
  fi
}

stop_recorded_process() {
  local pid=$1 started=$2

  [[ $pid =~ ^[1-9][0-9]*$ && $started =~ ^[0-9]+$ ]] || return 0
  python3 "$SUPERVM_STOP_PROCESS" "$pid" "$started" || return 1
  wait "$pid" 2>/dev/null || true
}

cleanup() {
  local status=$?

  trap - EXIT INT TERM
  set +o errexit
  if [[ ${runtime_active} == true ]]; then
    if stop_recorded_process "${vm_pid}" "${vm_started}"; then
      rm -f "${crosvm_control_socket}"
    else
      status=1
    fi
    if stop_recorded_process "${fs_pid}" "${fs_started}"; then
      rm -f "${lower_store_fs_socket}"
    else
      status=1
    fi
  fi
  if [[ -n ${metadata_pid:-} ]]; then
    stop_recorded_process "$metadata_pid" "${metadata_started:-}" || status=1
  fi
  if [[ -n ${metadata_work:-} ]]; then
    rm -rf "$metadata_work"
  fi
  [[ -z ${pending_closure_marker} ]] ||
    rm -f "${pending_closure_marker}"
  rm -f "${temporary_runner_root}"
  if [[ ${lease_active} == true ]]; then
    flock 8
    rm -f "${lease}"
    lease_active=false
    stop_shared_services_if_idle || status=1
    flock -u 8
  fi
  exit "${status}"
}

resolve_runtime_paths() {
  upper_store_dir=$(realpath -m "${positionals[0]}")
  if [[ -n ${XDG_RUNTIME_DIR:-} ]]; then
    runtime_dir=${XDG_RUNTIME_DIR}/supervm-v2
  elif [[ -d /dev/shm && -w /dev/shm ]]; then
    runtime_dir=/dev/shm/supervm-v2-${UID}
  else
    fail "XDG_RUNTIME_DIR is unset and no writable /dev/shm tmpfs is available"
  fi
  upper_store_dir_hash=$(printf '%s' "${upper_store_dir}" | sha256sum)
  upper_store_dir_hash=${upper_store_dir_hash%% *}
  vm_id=${upper_store_dir_hash:0:16}
  vm_runtime_dir="${runtime_dir}/vms/${vm_id}"
  lower_store_fs_socket="${runtime_dir}/${vm_id}-lower.sock"
  crosvm_control_socket="${vm_runtime_dir}/crosvm.sock"
}

initialize() {
  local LC_ALL=C
  local runtime_fs_type socket_path

  resolve_runtime_paths
  mkdir -p "${runtime_dir}"
  [[ -d ${runtime_dir} && ! -L ${runtime_dir} && -O ${runtime_dir} ]] ||
    fail "the SuperVM runtime must be a directory owned by the current user: ${runtime_dir}"
  chmod 700 "${runtime_dir}"
  runtime_fs_type=$(findmnt -n -o FSTYPE -T "${runtime_dir}" 2>/dev/null) ||
    fail "could not identify the filesystem backing ${runtime_dir}"
  [[ ${runtime_fs_type} == tmpfs ]] ||
    fail "the SuperVM runtime must be on tmpfs, but ${runtime_dir} is ${runtime_fs_type}"

  state_dir=${XDG_STATE_HOME:-${HOME}/.local/state}/supervm-v2
  if [[ ${SUPERVM_STORE_MODE:-local} == managed ]]; then
    [[ -z ${XDG_STATE_HOME:-} || $XDG_STATE_HOME == "$HOME/.local/state" ]] ||
      fail "managed store uses the account's default state directory; unset XDG_STATE_HOME"
  fi
  castore="${state_dir}/castore"
  leases_dir="${runtime_dir}/leases"
  store_socket="${runtime_dir}/store.sock"
  services_lock="${runtime_dir}/services.lock"
  # Keep the format generation in the filename so a future incompatible Snix
  # index cannot be mistaken for the current SNIXMIX1 layout.
  metadata_dir="$runtime_dir/index-generations"
  metadata_current="$metadata_dir/current"
  metadata_index_dirty="$metadata_dir/dirty"
  mkdir -p "$metadata_dir"
  imported_closures_dir="${runtime_dir}/imported-closures"
  runtime_state_file="${runtime_dir}/state-dir"
  mkdir -p "${leases_dir}" "${imported_closures_dir}" "${castore}/blobs" "${castore}/chunks" \
    "${state_dir}/store" "${state_dir}/dax-backing" "${upper_store_dir}"

  exec 9>"${upper_store_dir}/.supervm.lock"
  flock -n 9 ||
    fail "${upper_store_dir} is already in use by another SuperVM operation"

  lease="${leases_dir}/${vm_id}"
  prepared_dir="${state_dir}/prepared/${upper_store_dir_hash}"
  prepared_runner_root="${prepared_dir}/runner"
  temporary_runner_root="${prepared_dir}/runner.tmp.$$"
  mkdir -p "${vm_runtime_dir}" "${prepared_dir}"

  for socket_path in "${store_socket}" "${lower_store_fs_socket}" "${crosvm_control_socket}"; do
    if ((${#socket_path} > 107)); then
      fail "socket path is ${#socket_path} bytes, over the kernel's 107-byte limit: ${socket_path}"
    fi
  done

  lease_active=false
  runtime_active=false
  vm_pid=
  vm_started=
  fs_pid=
  fs_started=
  pending_closure_marker=

  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  exec 8>"${services_lock}"
}

select_store_endpoint() {
  local attempt
  case ${SUPERVM_STORE_MODE:-local} in
    local)
      ensure_castore
      storage_endpoint=$store_socket
      ;;
    managed)
      [[ -n ${XDG_RUNTIME_DIR:-} ]] || fail "managed store requires XDG_RUNTIME_DIR"
      storage_endpoint="$XDG_RUNTIME_DIR/supervm-store/store.sock"
      for ((attempt = 0; attempt < 100; attempt++)); do
        [[ ! -S $storage_endpoint ]] || break
        sleep 0.05
      done
      [[ -S $storage_endpoint ]] ||
        fail "managed Snix store is unavailable; start supervm-store.service with systemctl --user"
      ;;
    *) fail "SUPERVM_STORE_MODE must be local or managed" ;;
  esac
}

start_shared_services() {
  flock 8
  prune_leases
  bind_runtime_state
  create_lease
  select_store_endpoint
  export BLOB_STORE_ADDR="grpc+unix:${storage_endpoint}"
  export CHUNK_STORE_ADDR="grpc+unix:${storage_endpoint}"
  export DIRECTORY_SERVICE_ADDR="grpc+unix:${storage_endpoint}"
  export PATH_INFO_SERVICE_ADDR="grpc+unix:${storage_endpoint}"
  flock -u 8
}

lease_metadata_index() {
  flock 8
  select_metadata_index
  if ! ensure_metadata_index; then
    flock -u 8
    fail "could not build the shared metadata index"
  fi
  local closure_id
  closure_id=$(printf '%s' "${system}" | sha256sum)
  metadata_index_covers_closure "${closure_id%% *}"
  if [[ ${metadata_index_covers_closure_result} == false ]]; then
    flock -u 8
    fail "the published index does not cover ${system}; retry after an older session exits"
  fi
  exec 4>"$metadata_dir/$metadata_slot/lock"
  flock -s 4
  export SNIX_METADATA_INDEX="$metadata_index"
  flock -u 8
}
