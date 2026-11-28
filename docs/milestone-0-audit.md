# Milestone 0: Upstream Audit, Patch Dispositions, and Phase 1 Rebase Plan

- **Inspection date:** 2026-11-28 (UTC)
- **Baseline SuperVM commit:** `2f8691e` (`main`)
- **Pinned upstream pair chosen for Milestone 1:**
  - `crosvm`: `4cfcb4055c6227cfbe57d7002858de58524ba02f` (2026-11-25, canonical `main`)
  - `snix`: `1ec7a4a4666342e07b7eb9eaf90fa9913ec8fd92` (2026-11-28, canonical `canon`)

## 1. Observed Baseline vs. Upstream Changes

### 1.1 crosvm (`ffbf0df34699f9670db015962bac83d0d417d7e7` -> `4cfcb4055c6227cfbe57d7002858de58524ba02f`)
- **SHMEM protocol feature bit (`8ae81e773`, `cba2814b2`):** `VHOST_USER_PROTOCOL_F_SHMEM` moved from bit 21 (`0x0020_0000`, formerly `SHMEM_MAP`) to bit 22 (`0x0040_0000`, renamed `SHMEM`). Pairing `crosvm >= 8ae81e773` with `vhost 0.16.0` (bit 21) silently fails to negotiate `SHMEM` and disables DAX.
- **Device modularization (`164237cf5`, `eb4c6d49a`, `e43aeb157`, `3eeb5eaca`, `25cdc16b3`, `bfbb6ea4e`, `c81cd2a9d`, `8dc95caee`, `18c33eca1`, `6d8b1818a`, `fd4df6370`):** Built-in virtio devices moved into `devices/device_virtio_*` crates wired through `AnyVirtioDeviceModule`. `virtio_wl` gained an optional feature flag (`fd4df6370`), excluded by our `cargoBuildNoDefaultFeatures = true` build (`["balloon", "net"]`). `VirtioFsModule::create_jail` and `VirtioPmemExt2Module::create_jail` still fork a base minijail even with `--disable-sandbox`.
- **`RWF_DONTCACHE` (`3d6002c30`, `53eab0d3b`, `94c6604a2`, `e2fa2ea0c`, `3bae6e5be`):** Ready for Milestone 4 evaluation of private `state.img` volumes; `e2fa2ea0c` fixes a critical disk-header corruption bug in the initial write probe (which lags behind `nixpkgs` `pkgs.crosvm` at `b4a952843`).
- **Hardening & shutdown (`59a43fcd8`, `70f53985c`, `32d15165c`, `651ec4592`, `27e2c49c4`, `a8f1f1709`, `024b3cdbe`, `0460993e2`):** Remote `ExternalMapping`/`EXTERNAL_MAP` blocked, split-ring RAM bounds enforced, `KvmVm` dropped last on shutdown (fixes ARM64 stage-2 unmap stalls), and glibc 2.43 `madvise` rules added to all ARM64 seccomp policies.

### 1.2 Snix (`efbc95558ac72105dce13ee7bef679b766d0c69a` -> `1ec7a4a4666342e07b7eb9eaf90fa9913ec8fd92`)
- **gRPC `DirectoryService::get` drain (`c27950ab3`):** Implemented upstream with stricter `UnexpectedMessage` error and 4,000-get concurrency regression test (`grpc_concurrent_gets`). Supersedes `grpc-drain/0001`.
- **`BlobService` replaced by `BlobEngine` / `BlobStore` / `ChunkStore` (`fc01ca8d5`..`4455becad`, `d432415ac`, `f312106be`, `a78af2eac`, `1d4e7894c`):** `BlobService` and its protos were removed. `SnixStoreFs` uses `Arc<BE>` (`BE: BlobEngine + ?Sized`) and downcasts `BlobReader` to `blobstore::BlobReader<Arc<dyn ChunkStore>>` for `copy_limited`. CLI flags/env vars changed from `--blob-service-addr`/`BLOB_SERVICE_ADDR` to `--blob-store-addr`/`BLOB_STORE_ADDR` and `--chunk-store-addr`/`CHUNK_STORE_ADDR`.
- **`readdir` `d_type` fix (`3c493b72d`):** Fixed `S_IF*` -> `DT_*` in upstream `SnixStoreFs`. SuperVM's `shared-index/0003` carried the same `S_IF*` bug in `index_fuse_type` and must be fixed to `libc::DT_*` during rebase.
- **rust-vmm bump (`64f6d9c74`):** Bumped to `fuse-backend-rs =0.14.0`, `vhost =0.15.0`, `vhost-user-backend =0.21.0`, `virtio-bindings =0.2.7`, `virtio-queue =0.17.0`, `vm-memory =0.17.1`, `vmm-sys-util =0.15.0`. `vhost 0.15.0` lacks SHMEM entirely.
- **CppNix `path-info --json` ingestion (`a3e37185c`):** `snix store copy` natively parses CppNix >= 2.19 attrset-by-store-path `--json-format 1` output as well as list-of-objects.
- **Storage combinators & GC gap:** `cache`, `priority`, and `race` combinators exist on all four storage traits (`BlobStore`, `ChunkStore`, `DirectoryService`, `PathInfoService`), but none expose `delete` APIs; Milestone 3 must establish local-backend deletion/reclamation semantics explicitly.
- **`nix-daemon` protocol vs. implemented vs. authorized:** `SnixDaemon` (`snix/nix-daemon/src/lib.rs`) is read-write and completely unauthorized (implements `add_to_store_nar` writes and unfiltered `nar_from_path` without name verification; stubs `build_paths`, `add_temp_root`, `add_indirect_root` as `Ok(())`; returns unimplemented for `build_paths_with_results`, `build_derivation`, `query_missing`, `query_derivation_output_map`). Milestone 3 must expose an explicitly read-only, per-VM-authorized `NixDaemonIO` implementation over native `AF_VSOCK`.

## 2. Patch Dispositions

### crosvm
1. `0001-base-add-private-anonymous-memory-mappings.patch`: **Retain** (applies cleanly).
2. `0002-vm_memory-support-private-anonymous-RAM-regions.patch`: **Retain & rebase** (1 hunk in `devices/src/virtio/media.rs`).
3. `0003-vm_memory-span-adjacent-guest-memory-regions.patch`: **Retain** (applies cleanly on 1+2).
4. `0004-x86_64-coalesce-adjacent-E820-entries.patch`: **Retain** (applies cleanly).
5. `0005-crosvm-keep-virtio-fs-in-process-without-sandboxing.patch`: **Drop** — SuperVM exclusively uses `--vhost-user type=fs,socket=...` (verified in `microvm.nix` and `super/`), never built-in `PassthroughFs`. Add explicit rejection of `AnyVirtioDeviceModule::Fs(_)` under `--private-ram-map` in Patch 6.
6. `0006-crosvm-add-selective-private-RAM-maps.patch`: **Retain & rebase** (update `validate_config` to inspect `cfg.device_modules` for `PmemExt2` and `Fs`).
7. `0007-crosvm-name-private-guest-RAM-regions-for-host-accounting.patch`: **Retain & rebase**.
8. `0008-crosvm-seal-direct-boot-memory-before-KSM.patch`: **Retain & rebase in M1; redesign in M4** (portable MMIO protocol for x86_64 + ARM64).

### Snix
- `grpc-drain/0001`: **Drop** (superseded by `c27950ab3`).
- `fs-map/0001..0006`: **Drop** (inactive legacy Alioth transport).
- `forget/0001..0002`: **Retain & rebase** onto `1ec7a4a46`.
- `shmem-map/0001..0004`: **Retain, split deps, & port to `BlobEngine`**; add compile-time `VhostUserProtocolFeatures::SHMEM.bits() == 0x0040_0000` assertion.
- `fsmeta/0001..0004`: **Retain & port to `BlobEngine`**.
- `fsmeta/0005`: **Redesign on rebase** to lazily open `BlobEngine::open_read(&digest, Some(size))` while preserving upstream's `BlobReader<Arc<dyn ChunkStore>>` `copy_limited` fast path (with generic `Reader` fallback for mock tests).
- `shared-index/0001..0004`: **Retain, port to `BlobEngine`, and fix `S_IF*` -> `DT_*` bug** in `shared-index/0003`.
- `dax-window/0001`: **Retain & rebase**.
- `fuse-backend-rs/0001`: **Retain** (`fuse-backend-rs 0.14.0` and HEAD `506952b` still advertise FUSE 7.33; verified 7.36 `InitIn2`/`InitOut`/`Attr`/`ENOSYS` compliance).

## 3. Dependency & Protocol Compatibility Matrix

- `crosvm 4cfcb4055` requires `VHOST_USER_PROTOCOL_F_SHMEM = 0x0040_0000` (bit 22).
- `vhost >= 0.17.0` / `vhost-user-backend >= 0.23.0` fixed the bit (`b829d90`) but depend on `vm-memory ^0.18.0` and `virtio-queue ^0.18.0`, which conflict with `fuse-backend-rs 0.14.0` (`vm-memory =0.17.1`, `virtio-queue ^0.17.0`).
- **Milestone 1 resolution:** Pin the cohesive `vm-memory =0.17.1` / `virtio-queue =0.17.0` stack (`fuse-backend-rs =0.14.0`, `vhost =0.16.0`, `vhost-user-backend =0.22.0`, `virtio-bindings =0.2.7`, `vmm-sys-util =0.15.0`) and apply a 1-hunk `crateOverrides.vhost` patch backporting `rust-vmm/vhost@b829d90` (`SHMEM = 0x0040_0000`), guarded by a compile-time `assert!` in `virtiofs.rs`.
- **crosvm packaging:** Pin `crosvm 4cfcb4055` explicitly in `flakes/crosvm/flake.nix` (`fetchSubmodules = true`, `rustPlatform.fetchCargoVendor`) rather than depending on nixpkgs' older `pkgs.crosvm`.

## 4. ARM64 Feasibility Summary

- Upstream crosvm `arch/src/fdt.rs` already coalesces adjacent `GuestMemory` regions in FDT `/memory`, `kernel_loader/src/arm64.rs` already gets cross-region loading from Patch 3, and glibc 2.43 seccomp + ARM64 shutdown latency fixes are in `4cfcb4055`.
- Remaining M4 prerequisites before declaring ARM64 parity: portable MMIO boot-seal device + guest driver (replacing x86 port `0x5050`), ARM64 range emitter supporting the exact ARM64 boot image/load address and host/guest page-size matrix (4K/16K/64K alignment vs KVM, `SUBSECTION_SIZE`, `FUSE_DAX_SHIFT`), ARM64 runtime text-patching audit (`alternatives`, `STATIC_CALL`, `CFI`, `HOTPLUG_CPU`, `RODATA_FULL`), sandbox restoration, and native ARM64 KVM validation.

## 5. Two-Component Boundary

1. **crosvm-based VMM:** virtual hardware, guest memory layout, direct boot, boot sealing, selective KSM, device isolation, per-VM lifecycle/control/accounting.
2. **Snix-based tool/daemon:** in-process storage composition, closure ingestion, authoritative CID allocation and VM leases, immutable versioned metadata index generations, sharing policy engine, digest-keyed DAX cache and GC coordination, native read-only authorized `AF_VSOCK` Nix-daemon listener, and isolated per-VM/per-trust-domain virtio-fs worker subprocesses.
