# crosvm private RAM maps and boot memory sealing

The root flake builds `.#vmm` for both x86_64 and ARM64 Linux from one crosvm patch set intended to make KSM mergeability safe
and explicit for selected guest kernel text pages. It maps chosen
guest-physical ranges as private anonymous memory, seals them read-only in both
KVM and host mappings after a one-way guest-to-VMM boot handshake, and only
then marks them `MADV_MERGEABLE`. The rest of guest RAM stays descriptor-backed
for out-of-process devices.

The source is pinned directly to upstream crosvm revision
`4cfcb4055c6227cfbe57d7002858de58524ba02f` (2026-11-25), which includes the
finalized vhost-user `VHOST_USER_PROTOCOL_F_SHMEM` feature bit (`0x0040_0000`),
device crate modularization, `RWF_DONTCACHE` block support (with the offset-0
probe fix), remote `ExternalMapping` restrictions, split-ring RAM bounds
checks, ARM64 shutdown ordering, and ARM64 seccomp updates.

## Behavior

- `--private-ram-map PATH` makes only the listed ranges private anonymous
  memory and omits them from vhost-user memory tables.
- `--private-ram-mergeable` appends `supervm_seal` to the kernel command line
  and arms the one-way boot sealing protocol. Selected ranges remain writable
  and **not** KSM-eligible during early kernel initialization.
- When the guest kernel finishes early initialization and triggers the seal
  handshake, crosvm stops all vCPUs, re-registers every private RAM KVM slot
  with `KVM_MEM_READONLY`, installs an MMIO write-trap over those GPAs, calls
  `mprotect(PROT_READ)` on the host mappings, rejects discard/zero/restore on
  sealed ranges, and only then applies `MADV_MERGEABLE`.
- Any invalid/repeated seal request, partial seal failure, or attempted guest
  write to sealed boot memory terminates the VM fail-closed rather than
  resuming an unsealed or partially sealed guest.
- Private ranges receive `MADV_DONTFORK`, preventing divergent child COW state
  for descriptorless memory.
- crosvm handles reads, writes, kernel loading, and adjacent-region access
  across mapping boundaries transparently.

Vhost-user virtio-fs works provided descriptor chains do not reference private
ranges. Normal kernels allocate virtio buffers from writable memory, but an
unprotected VM has no IOMMU enforcement of that rule. A malicious driver can
therefore submit a private text address; the backend cannot service it through
the vhost-user memory table and completes the failed descriptor cleanly without
affecting other VMs.

## Build

Run `nix build .#vmm` from the repository root. The package installs
`bin/crosvm`; `nix run .#vmm -- --help` runs it directly. The root flake's
`overlays.default` also supplies it as `pkgs.crosvm`.

## Running

```sh
crosvm run \
  --disable-sandbox \
  --private-ram-map /nix/store/...-guest-kernel-image-ranges/ranges.json \
  --private-ram-mergeable \
  [other crosvm arguments] \
  /nix/store/...-guest-kernel-image-ranges/kernel-image
```

The map contains absolute guest-physical ranges and is independent of kernel and
architecture metadata. The companion x86-64 artifact bundles the exact `vmlinux`
ELF image described by its map; boot that image so its linked addresses match.

Private RAM maps currently require KVM and `--disable-sandbox`. They reject
protected VMs, vmm-swap, file-backed RAM, VFIO, `pmem-ext2`, built-in
virtio-fs (`--shared-dir ...:type=fs`, which forks a base minijail even without
sandboxing), huge pages, locked guest memory, GPU udmabuf, virtio-video,
virtio-media, and non-filesystem vhost-user frontends. In-process devices and
vhost-user filesystem frontends remain supported. Boot memory sealing currently
with the packaged kernel-text manifest requires a fresh x86-64 direct
kernel boot. ARM64 has a separate single-page MMIO seal fixture, not a
general kernel-text sealing profile.

Schema version 1 requires only a page size and absolute GPA ranges:

```json
{
  "schemaVersion": 1,
  "pageSize": 4096,
  "ranges": [
    {
      "guestPhysicalStart": 16777216,
      "length": 1048576
    }
  ]
}
```

Ranges must be non-empty, page-aligned, non-overlapping, and contained within
one ordinary guest RAM region. Unknown fields are ignored for forward
compatibility.

## Patch set

The numbered patches in [`patches/`](patches/) are applied in lexical
order by [`package.nix`](package.nix) on both architectures. The earlier
in-process virtio-fs patch was dropped in the rebase: the supported Snix
path uses vhost-user virtio-fs instead.

Patch 6 names each private range `crosvm_guest_private` with
`PR_SET_VMA_ANON_NAME`, so it shows as `[anon:crosvm_guest_private]` in
`/proc/<pid>/smaps` and host memory accounting can attribute the carve-out as
guest RAM. Naming needs a host kernel built with `CONFIG_ANON_VMA_NAME`; without
it the request is a silent no-op and the ranges stay identifiable by their
`MADV_MERGEABLE` (`mg`) VmFlag after sealing.
