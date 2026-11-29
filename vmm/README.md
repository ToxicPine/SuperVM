# crosvm boot memory sealing

The root flake builds `.#vmm` for x86_64 and ARM64 Linux from one crosvm patch
series. The VMM starts with writable shared RAM. At the boot handshake it pauses
the vCPUs, moves the guest's selected ranges into private anonymous memory, and
protects the new mappings in KVM and on the host. It clears the old copies from
the shared backing before starting virtio queues and resuming the guest.

- `--private-ram-seal` seals the reported ranges.
- `--private-ram-mergeable` also marks the sealed ranges `MADV_MERGEABLE` before
  resuming. Use this flag only for guests trusted to select the ranges eligible
  for KSM.

Both flags use the same kernel image. A malformed or repeated request, a partial
failure, or a guest write to sealed RAM ends the VM. The virtio-fs backend
receives descriptors for writable RAM only. See the
[guest seal contract](../docs/guest-seal.md).

## Build and run

Run `nix build .#vmm` from the repository root. The package installs
`bin/crosvm`. The root flake's `overlays.default` also supplies it as
`pkgs.crosvm`.

```sh
crosvm run --hypervisor kvm --disable-sandbox --private-ram-seal \
  --initrd ./initrd --params "$(cat ./boot-artifacts/cmdline)" \
  ./boot-artifacts/kernel
```

The VMM has no storage-specific options. Guest files attach through
`--vhost-user type=fs`, with `--require-fs-shmem SOCKET` to refuse a backend
that cannot serve DAX mappings. A guest that asks the host for Nix metadata uses
the ordinary `--vsock CID` device.

Sealing requires a fresh direct kernel boot with KVM and `--disable-sandbox`.
The supported external RAM consumer is vhost-user virtio-fs. The sealed mappings
use `MADV_DONTFORK`. On hosts with `CONFIG_ANON_VMA_NAME`, they appear as
`[anon:crosvm_guest_private]` in `/proc/<pid>/smaps`.

The source is pinned to crosvm `4cfcb4055c6227cfbe57d7002858de58524ba02f`. The
package applies the [ordered patches](patches/) on both architectures.
