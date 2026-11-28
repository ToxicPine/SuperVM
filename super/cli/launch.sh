load_prepared_runner() {
  [[ -L ${prepared_runner_root} && -e ${prepared_runner_root} ]] ||
    fail "guest is not prepared; run 'supervm prepare' first"
  runner=$(readlink -f "${prepared_runner_root}")
  [[ -e ${runner}/share/microvm/system ]] ||
    fail "prepared guest is missing its system closure"
  system=$(readlink -f "${runner}/share/microvm/system")
  [[ -r ${runner}/share/microvm/dax-mode ]] ||
    fail "prepared guest is missing its DAX policy; run 'supervm prepare' again"
  [[ -f $runner/share/microvm/base-initrd && -f $runner/share/microvm/private-boot-v1 ]] ||
    fail "prepared guest lacks private metadata boot support; run supervm prepare again"
  [[ -r $runner/share/microvm/guest-system ]] ||
    fail "prepared guest lacks architecture metadata; run supervm prepare again"
  local guest_system
  guest_system=$(<"$runner/share/microvm/guest-system")
  [[ $guest_system == "$SUPERVM_SYSTEM" ]] ||
    fail "prepared guest architecture $guest_system does not match launcher $SUPERVM_SYSTEM"
  dax_mode=$(<"${runner}/share/microvm/dax-mode")
  case ${dax_mode} in
    inode | always) ;;
    never)
      [[ ${dax_window_set} == false ]] || fail "--dax-window requires DAX to be enabled"
      ;;
    *) fail "invalid DAX policy in prepared guest: ${dax_mode}" ;;
  esac
}

warn_if_ksm_disabled() {
  local run_file=/sys/kernel/mm/ksm/run

  if [[ ! -r ${run_file} ]]; then
    echo "supervm: warning: KSM is unavailable; some guest memory will not be deduplicated" >&2
  elif [[ $(<"${run_file}") != 1 ]]; then
    echo "supervm: warning: KSM is disabled; some guest memory will not be deduplicated" >&2
  fi
}

reset_vm_sockets() {
  # initialize holds the upper-store lock. Per-VM children inherit it,
  # preventing a new launch from unlinking sockets while an old one drains.
  rm -f "${lower_store_fs_socket}" "${crosvm_control_socket}"
  runtime_active=true
}

find_lower_store_tag() {
  local share_dir

  lower_store_tag=
  for share_dir in "${runner}"/share/microvm/virtiofs/*/; do
    [[ -e ${share_dir}socket ]] || continue
    [[ $(<"${share_dir}socket") == "${lower_store_fs_socket}" ]] || continue
    lower_store_tag=$(basename "${share_dir}")
    break
  done
  [[ -n ${lower_store_tag} ]] ||
    fail "no virtio-fs share in the runner uses ${lower_store_fs_socket}"
}

start_vm_filesystem() {
  local attempt supervisor_pid=$BASHPID
  local -a dax_args=()
  local ready_file=${vm_runtime_dir}/filesystem.ready marker
  rm -f -- "$ready_file" || fail "could not reset filesystem readiness"


  if [[ ${dax_mode} != never ]]; then
    dax_args=(--dax-backing-dir "${state_dir}/dax-backing" --dax-window-size "${dax_window}")
  fi
  if [[ ${dax_mode} == always ]]; then
    dax_args+=(--dax-allow-unmarked)
  fi
  echo "supervm: starting lower-store filesystem (tag ${lower_store_tag}, dax=${dax_mode})"
  # This daemon runs once per VM, so its idle footprint multiplies. Two
  # runtime workers are plenty for one guest's request stream, and immediate
  # purging stops the allocator from retaining boot-burst memory. Purging
  # only works if the allocator's arena stays on ordinary pages: left to
  # advise MADV_HUGEPAGE, mimalloc treats the arena as hugepage-backed and
  # never purges it, so whenever the kernel obliges with 2 MiB pages the
  # boot-burst peak (~16 MiB) stays resident for the life of the VM.
  #
  # The guest populates page metadata on demand in 16 MiB chunks, releasing
  # empty chunks after range reclaim or inode eviction. The window limits
  # concurrent mappings; unused capacity no longer allocates page metadata.
  # 64 KiB ranges pack small files tightly. Reclaim starts at 80% occupancy,
  # so the 1 GiB default starts reclaiming at about 819 MiB of assigned ranges.
  MIMALLOC_ALLOW_LARGE_OS_PAGES=0 MIMALLOC_PURGE_DELAY=0 \
    TOKIO_WORKER_THREADS=2 \
    python3 "$SUPERVM_OWNED_WORKER" "$supervisor_pid" snix store virtiofs \
    --closure-root "${system}" \
    "${dax_args[@]}" \
    --ready-file "$ready_file" \
    --tag "${lower_store_tag}" \
    "${lower_store_fs_socket}" >"${runtime_dir}/${vm_id}-fs.log" 2>&1 6>&- 8>&- &
  fs_pid=$!
  process_start_time "${fs_pid}"
  fs_started=${process_start_time_result}
  [[ -n ${fs_started} ]] ||
    fail "could not inspect lower-store filesystem process ${fs_pid}"

  for ((attempt = 0; attempt < 600; attempt++)); do
    kill -0 "${fs_pid}" 2>/dev/null ||
      fail "lower-store filesystem exited during startup"
    if [[ -S ${lower_store_fs_socket} && -f $ready_file ]] &&
       IFS= read -r marker <"$ready_file" && [[ $marker == ready ]]; then
      return
    fi
    sleep 0.05
  done
  fail "timed out starting lower-store filesystem"
}

reserve_pooled_vsock_cid() {
  local directory=$1 pool_size=$2 first_index=$3
  local offset candidate lock_path
  for ((offset = 0; offset < pool_size; offset++)); do
    candidate=$((1024 + (first_index + offset) % pool_size))
    lock_path="$directory/$candidate"
    [[ -f $lock_path && ! -L $lock_path ]] || return 2
    exec 6<"$lock_path" || return 2
    if flock -n 6; then
      vsock_cid=$candidate
      return 0
    fi
    exec 6<&-
  done
  return 1
}

allocate_vsock_cid() {
  local attempt candidate cid_dir host_pool=/run/supervm-cids
  if [[ -e $host_pool || -L $host_pool ]]; then
    [[ -d $host_pool && ! -L $host_pool ]] || fail "invalid host vsock CID pool"
    reserve_pooled_vsock_cid "$host_pool" 256 "$RANDOM" ||
      fail "host vsock CID pool is unavailable or exhausted"
    return 0
  fi

  echo "supervm: using runtime-local CID reservations; no host-wide pool is configured" >&2
  cid_dir="$runtime_dir/cids"
  mkdir -p "$cid_dir"
  # Do not draw from the range assigned to the host-managed pool.
  for ((attempt = 0; attempt < 128; attempt++)); do
    candidate=$((1280 + RANDOM))
    exec 6>"$cid_dir/$candidate"
    if flock -n 6; then
      vsock_cid=$candidate
      return
    fi
    exec 6>&-
  done
  fail "could not reserve a vsock CID in the runtime directory"
}

start_private_metadata() {
  local attempt port supervisor_pid=$BASHPID
  metadata_work=$(mktemp -d "$vm_runtime_dir/metadata.XXXXXX")
  (umask 077; head -c 32 /dev/urandom >"$metadata_work/token")
  python3 "$SUPERVM_OWNED_WORKER" "$supervisor_pid" snix nix-daemon -l vsock:2:4294967295 \
    --closure-root "$system" --peer-cid "$vsock_cid" \
    --metadata-token-file "$metadata_work/token" --ready-file "$metadata_work/port" \
    >"$metadata_work/listener.log" 2>&1 6>&- 8>&- &
  metadata_pid=$!
  process_start_time "$metadata_pid"
  metadata_started=$process_start_time_result
  for ((attempt = 0; attempt < 600; attempt++)); do
    if ! kill -0 "$metadata_pid" 2>/dev/null; then
      cat "$metadata_work/listener.log" >&2
      fail "scoped metadata listener exited during startup"
    fi
    if IFS= read -r port < <(cat "$metadata_work/port" 2>/dev/null); then
      python3 "$SUPERVM_PRIVATE_INITRD" "$runner/share/microvm/base-initrd" \
        "$metadata_work/initrd" "$metadata_work/token" "$port"
      rm -f "$metadata_work/token"
      return
    fi
    sleep 0.05
  done
  fail "timed out starting scoped metadata listener"
}

check_boot_profile() {
  local host_page_size
  host_page_size=$(getconf PAGESIZE) || fail "could not determine host page size"
  [[ $host_page_size =~ ^[1-9][0-9]*$ ]] || fail "invalid host page size"
  case $SUPERVM_SYSTEM in
    x86_64-linux)
      [[ $host_page_size == 4096 ]] ||
        fail "x86_64 sealed boot requires 4096-byte host pages; found $host_page_size"
      warn_if_ksm_disabled
      ;;
    aarch64-linux)
      [[ $dax_mode == never ]] || fail "ARM64 development boot requires dax=never"
      echo "supervm: ARM64 development boot (no sealing, KSM, or DAX)"
      ;;
    *) fail "unsupported launcher architecture $SUPERVM_SYSTEM" ;;
  esac
  echo "supervm: host page size $host_page_size bytes"
}

run_launch() {
  local status exited_pid supervisor_pid=$BASHPID

  load_prepared_runner
  check_boot_profile
  python3 "$SUPERVM_CHECK_KVM" || return 1
  start_shared_services
  # Preparation survives reboot even though runtime coverage markers do not.
  ensure_system_ingested
  lease_metadata_index
  allocate_vsock_cid

  echo "supervm: vm ${vm_id} (cid ${vsock_cid})"
  reset_vm_sockets
  find_lower_store_tag
  start_vm_filesystem
  exec 4>&-
  start_private_metadata
  exec 5<"$metadata_work/initrd"
  rm -f "$metadata_work/initrd"

  echo "supervm: booting"
  cd "${vm_runtime_dir}"

  # An explicit stdin duplication keeps the serial console attached when the
  # child runs asynchronously. Waiting in the shell lets INT and TERM run the
  # cleanup trap immediately instead of being deferred until crosvm exits.
  SUPERVM_INSTANCE_CID="$vsock_cid" \
    python3 "$SUPERVM_OWNED_WORKER" "$supervisor_pid" "${runner}/bin/microvm-run" 0<&0 8>&- &
  vm_pid=$!
  exec 5<&-
  process_start_time "${vm_pid}"
  vm_started=${process_start_time_result}
  [[ -n ${vm_started} ]] ||
    fail "could not inspect VM process ${vm_pid}"

  set +o errexit
  wait -n -p exited_pid "$vm_pid" "$metadata_pid" "$fs_pid"
  status=$?
  if [[ ${exited_pid:-} != "$vm_pid" ]]; then
    echo "supervm: VM worker exited before crosvm" >&2
    if [[ $status == 0 ]]; then status=1; fi
  fi
  set -o errexit
  return "${status}"
}

run_control() {
  local operation
  resolve_runtime_paths
  [[ -d $runtime_dir && ! -L $runtime_dir && -O $runtime_dir &&
    -d $vm_runtime_dir && ! -L $vm_runtime_dir && -O $vm_runtime_dir &&
    -S $crosvm_control_socket ]] ||
    fail "no crosvm control socket for $upper_store_dir"
  case $subcommand in
    stats) operation=balloon_stats ;;
    shutdown) operation=powerbtn ;;
    *) fail "invalid control operation" ;;
  esac
  timeout 5s crosvm "$operation" "$crosvm_control_socket"
}
