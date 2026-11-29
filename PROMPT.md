# SuperVM

## Objective

Build and ship two independently usable Linux executables on the
`supervm-two-component` branch. Keep the old launcher and legacy deployment
dependencies out of this branch.

- **crosvm** owns one VM's direct boot, guest RAM, sealing, virtual devices,
  state disk attachment, TAP networking, console, and lifecycle.
- **Snix** owns closure preparation, storage, sharing policy, metadata,
  virtio-fs, the read-only guest Nix protocol, and storage reclamation. Its
  commands can serve scoped endpoints directly. Worker subprocesses may
  run the same executable where isolation calls for it.

Compose the binaries explicitly with their CLIs. A developer can build an
image from a NixOS configuration, ingest its system closure with Snix,
start the Snix endpoints, and give crosvm the boot inputs and endpoint
paths. Keep Nix evaluation and build orchestration outside the VMM.
NixOS modules may express host services and guest configuration.

Use one upstream revision, patch series, and package expression per
component across x86_64-linux and aarch64-linux. Keep changes small and
organized by responsibility. Legacy launcher, artifact, flag, and protocol
compatibility is unnecessary.

## Repository layout

- `vmm/` and `snix/` contain the two component builds and their patches.
- `guest/` contains the guest kernel configuration and patches, the guest
  NixOS store module, and guest-side helpers.
- `nix/` contains host NixOS integration and host-side tools.
- `example/` contains a sample NixOS configuration and the builder for
  standard direct-boot inputs. Use one example across both architectures
  and require callers to pass an explicit evaluated NixOS configuration.
  The output includes the kernel, base initrd, system closure root, kernel
  command line, and a descriptor for required devices and page sizes.
- `tests/` contains shared test runners and fixtures with architecture-specific
  inputs where needed. Keep implementation status and evidence in `docs/`.

## Guest-reported sealing

The patched kernel reports the guest-physical ranges it wants to freeze
after its boot-time updates. The VMM validates report size, ordering,
alignment, slot budget, and containment in ordinary RAM. Seal-only mode
uses the report directly. It needs no host range file, kernel trailer,
ELF symbol scan, preallocated private ranges, or comparison of the bytes
to the boot artifact.

Boot with ordinary writable RAM. Hold device activation and RAM export
until sealing. On receipt of the one-shot report, stop all vCPUs and
quiesce device access. Copy the selected bytes to descriptorless backing,
make those pages read-only in both the host mapping and KVM, and remove
their old bytes from the device-visible backing. Publish the new RAM
layout before starting virtio queues. Only the writable RAM goes into
vhost memory tables. Keep the transition fail-closed. A VM restart starts
with fresh writable RAM. Use one protocol and state machine on both
architectures, with architecture-appropriate discovery and transport.

Treat Snix as a trusted service in the initial manual composition.
Keep its writable guest mappings limited to the exported RAM. Preserve
closure authorization and reject device access to sealed memory. State
exactly which configurations require disabling crosvm sandboxing and
what isolation was verified.

KSM is an explicit operator opt-in for trusted guests. Both modes
use the guest report to select ranges. In KSM mode, enable merging for
those ranges only after they are host- and KVM-read-only and before
resuming the VM. Keep the same range validation in both modes.
Read-only enforcement prevents changes to frozen pages and the
corresponding guest-triggered KSM copy-on-write. Equality, timing, and
cache side channels remain possible with sharing.

Use core kernel text for sealing on both architectures. Derive the report
in the kernel from its actual boot placement and audited immutable ranges. Audit runtime text updates, alternatives, static
calls/keys, tracing and CPU hotplug before broadening coverage. Record
which guest/host page sizes and KVM configurations were exercised. ARM64
support is in scope even when native validation hardware is unavailable.

## Snix and the component contract

Compose local Snix storage services where possible and preserve useful
remote service support. Provide bounded, verified closure ingestion with
explicit trust inputs. Scope the guest filesystem and Nix daemon to the
same authorized closure, including inode-based lookup, NAR export, and
DAX requests. Preserve the guest-private writable upper store.

Support content-addressed DAX backing, per-inode `nix-support/fsmeta`
selection, explicit `dax=never` and `dax=always`, and an inspectable operator
policy for stock closures. Make fallback and policy decisions visible.
Use versioned immutable metadata generations with bounded lease
retention. Coordinate reclamation with ingestion, readers, open
descriptors, and mappings. Report reclaimable disk separately from
mapped memory.

Keep any VMM-to-Snix control protocol small and versioned. Bind authorized
closure roots, trust domain and sharing policy to a VM instance and its
transport. Allocate CIDs with authoritative ownership and release or
quarantine them on teardown. Account for endpoint readiness, cancellation
and crash recovery. In the standalone metadata path, crosvm attaches over a private host
Unix socket and sends a duplicate of its reserved kernel vsock
descriptor. Snix checks the peer CID and retains that descriptor until
its listener and connections have shut down. The guest learns only the
port through its kernel command line. A peer CID is a transport attribute. A stale lease
or reused CID must never inherit authority.

## Verification and completion

Keep the rebase audit and exact upstream revisions in the repository.
Verify the pinned pair by compiling and testing the actual SHMEM and FUSE
operations together. Record capabilities, implemented operations, and
authorization separately.

Use native Linux/KVM for runtime evidence on each architecture. Exercise
boot and seal, read-only enforcement, delayed device activation, selective
KSM, DAX map and reclaim, balloon/page reporting, closure authorization,
authorized and rejected Nix protocol operations, and VM churn. Exercise
resource bounds, concurrent ingestion and cleanup, and failure recovery.
Use representative workloads to measure private and shared memory, CPU,
I/O and latency. Count shared pages once and report KSM convergence
separately. Record the actual hardware, versions, commands and limitations.
Compilation and evaluation count toward build support. Native sharing
and isolation claims require measurements on the relevant hardware.

Test migration where existing state disks and stores are still useful.
Document data-format changes, required conversions, and rollback where
possible. Finish each slice with its result, reproducible tests and the
remaining release gates.
