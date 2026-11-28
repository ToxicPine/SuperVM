# Mature SuperVM into One Cohesive VMM and One Cohesive Snix Tool/Daemon

## Objective

Evolve https://github.com/ToxicPine/SuperVM into two cohesive, independently testable components:

1. A crosvm-based VMM that owns virtual hardware, guest memory, direct boot,
   boot sealing, selective KSM, device isolation, and per-VM execution/control.
2. A Snix-based tool/daemon that owns shared storage, closure ingestion and
   authorization, DAX materialization, metadata indexes, virtio-fs endpoints,
   guest Nix-store access, and storage reclamation.

Use thin NixOS host and guest modules for declarative configuration and service
management. Target both x86_64-linux and aarch64-linux as first-class release
platforms.

“Two components” means two primary executable artifacts with clear ownership
and a documented interface. Either executable may run worker subprocesses
where isolation requires them. Do not sacrifice security boundaries to
achieve a literal two-process deployment.

Work incrementally from a verified, rebased stack. Preserve the existing
memory-sharing mechanisms while reducing the amount of SuperVM-specific
integration code and long-term upstream divergence.

## Current Design and Constraints

SuperVM currently combines:

- Selective KSM of explicitly identified guest kernel text/read-only ranges,
  enabled after a one-way guest-to-VMM sealing transition.
- Content-addressed host files mapped into guests through virtio-fs DAX.
- Per-inode sharing declarations in nix-support/fsmeta.
- A shared read-only metadata index.
- Guest DAX metadata allocation/reclamation and free-page reporting.

The current integration also includes shell-managed processes, local gRPC
connections, a socat metadata bridge, an x86-specific seal transport, and
selective private RAM that requires disabling crosvm sandboxing.

Inspect the repository before treating any of these descriptions as current.
Distinguish observed behavior, intended behavior, and unverified claims.

## Non-Negotiable Properties

### Sharing and isolation

- Never broaden KSM eligibility to arbitrary guest memory.
- Enable kernel-page merging only after the selected ranges have completed
  the validated sealing transition.
- Preserve content-addressed DAX sharing and shared metadata accounting.
- Enforce each VM's authorized store view on both virtio-fs and the
  Nix-daemon protocol.
- Treat guest requests, inode numbers, GPAs, mapping offsets, and protocol
  messages as untrusted.
- Make sharing policy explicit, inspectable, and reproducible.
- Do not claim elimination of cache side channels. State precisely which
  sharing-related threats the design addresses and which remain.

### Architecture support

- Design common interfaces for x86_64 and ARM64 from the start.
- Establish native boot on both architectures before declaring portability.
- Require native hardware validation of sealing, KSM, DAX, and device
  isolation before declaring feature parity.
- Record supported host/guest page-size combinations. Do not assume every
  combination of 4 KiB, 16 KiB, and 64 KiB is valid.
- Validate alignment against host mapping granularity, KVM requirements,
  guest page size, DAX allocation units, and file offsets.
- Do not enable an architecture in release outputs merely because it builds.

An explicitly selected mode with reduced sharing is acceptable during
development if reported accurately. Silent security or performance fallback
is not.

### Maintainability and resource bounds

- Keep upstream patches small, independently justified, and testable.
- Keep SuperVM deployment policy outside generic upstream libraries.
- Prefer existing upstream mechanisms when they meet the requirements.
- Bound materialization work, file descriptors, metadata generations,
  per-VM queues, and storage growth.
- Measure private memory, shared memory, CPU cost, and I/O effects when
  changing the process model or caching behavior.

## Milestone 0: Establish the Facts and Rebase Plan

The first deliverable is an audit and concrete Phase 1 plan. Do not begin the
production implementation or change committed pins before presenting it.

Inspect the current pins, patch composition, build features, launch path,
and relevant upstream changes. Use exact source revisions and primary
sources; record the inspection date.

The following are investigation leads, not instructions to trust particular
versions or apply patches mechanically:

### crosvm leads

- Current SuperVM base: ffbf0df34699f9670db015962bac83d0d417d7e7.
- Previously inspected upstream revision:
  4cfcb4055c6227cfbe57d7002858de58524ba02f.
- SHMEM protocol changes in 8ae81e773 and cba2814b2.
- Device modularization, including virtio-fs, block, networking, and vsock.
- RWF_DONTCACHE support and subsequent fixes/documentation.
- Virtqueue validation, remote ExternalMapping restrictions, shutdown
  ordering, and ARM64 seccomp changes.

### Snix leads

- Current SuperVM base: efbc95558ac72105dce13ee7bef679b766d0c69a.
- Previously inspected upstream revision:
  1ec7a4a4666342e07b7eb9eaf90fa9913ec8fd92.
- BlobService replacement by BlobEngine, BlobStore, and ChunkStore.
- SnixStoreFs migration in f312106be and removal of serve_blob_reads.
- gRPC Get stream draining in c27950ab3.
- Dependency changes in 64f6d9c74, including removal of the old
  fuse-backend-rs vhost-user-fs feature.
- CppNix path-info JSON ingestion, directory entry types, and Nix-daemon
  protocol/implementation changes.

Produce:

1. An upstream capability assessment identifying work already done for us,
   partial solutions, and remaining SuperVM work.
2. A disposition for every active patch: drop, retain, redesign, split, or
   upstream, with evidence and affected tests.
3. A compatible dependency and protocol matrix, including SHMEM negotiation,
   FUSE per-inode DAX support, Rust dependencies, and Nix-generated build files.
4. A recommended pair of pinned upstream revisions and the reasons for
   choosing them. Prefer a reproducible tested pair over a moving HEAD.
5. A rebase/build/runtime validation plan and an ARM64 feasibility assessment.
6. A proposed component boundary and ownership model.

Distinguish protocol support from an implemented operation and from an
authorized operation. Do not count a new protocol enum as a working service.

Present the audit and implementation plan for review before changing pins.

## Milestone 1: Rebase and Recover a Tested Baseline

Rebase crosvm and Snix as one integration milestone. Keep their changes
separately reviewable and publish the resulting pins as a tested pair.

### crosvm

- Reassess all eight patches against the selected upstream.
- Determine whether the built-in virtio-fs/PassthroughFs patch is exercised
  by SuperVM's supported path before dropping it.
- Preserve and test private mappings, adjacent-region access, boot memory
  layout, accounting labels, and sealing.
- Revalidate feature selection after device crate refactoring. Crate
  separation alone does not prove a lower runtime footprint.
- Update documentation that describes pre-sealing behavior.

### Snix

- Remove patches whose behavior is demonstrably implemented upstream,
  including the gRPC drain fix if confirmed.
- Port DAX materialization, fsmeta, metadata indexing, and window control
  to the current BlobEngine APIs.
- Select compatible rust-vmm dependency versions from their actual APIs,
  feature bits, and build results. Do not assume independently selecting
  the newest crate versions produces a compatible stack.
- Verify whether the FUSE protocol-version patch is still necessary and
  whether advertising that version matches the implementation's behavior.
- Regenerate required Cargo/Nix dependency artifacts reproducibly.

### Integration gate

Test actual SHMEM negotiation and mapping, not just compilation. Include
clear failure for incompatible frontend/backend combinations.

Before proceeding, recover the existing x86_64 behavior:

- Boot and successful seal.
- Verified kernel-page merging between compatible guests.
- dax=never, dax=inode, and explicit dax=always behavior.
- Shared file backing and metadata accounting.
- DAX reclaim, FORGET, balloon/page reporting, and repeated VM churn.

Record what was tested, hardware/kernel details, and remaining limitations.

## Milestone 2: Define the Two-Component Contract

Define the smallest versioned control interface needed between the VMM and
Snix daemon before implementing either broad rewrite.

Specify:

- VM identity, trust domain, allowed closure roots, sharing policy, and
  artifact versions.
- CID ownership and allocation. Use an authoritative collision-free
  allocation mechanism rather than truncated hashes.
- Endpoint creation, readiness, cancellation, and teardown.
- Registration leases or equivalent ownership, crash recovery, and safe
  CID reuse.
- Index-generation and storage-root lifetimes.
- Peer authentication, protocol-version negotiation, and error reporting.

A vsock peer CID identifies a registered transport peer; it is not sufficient
on its own as durable identity or authorization. Define how host-side
registration binds that CID to the current VM instance.

Specify what happens if the VMM, daemon, or one worker crashes. Prevent a
stale registration or reused CID from inheriting another VM's authority.

Keep protocol messages explicit and minimal. Avoid exposing Snix internals
through a generic remote-object interface.

## Milestone 3: Consolidate the Snix Tool/Daemon

Build on the rebased Snix libraries. Prefer adding the required composition
and APIs without creating a parallel storage implementation.

### Storage composition

- Compose local BlobEngine, DirectoryService, and PathInfoService objects
  directly in process where appropriate.
- Remove unnecessary local gRPC hops.
- Preserve remote-service support where useful.
- Verify availability and semantics of cache/priority/race combinators
  before selecting them.

### Guest-serving boundary

- Replace socat with a native vsock listener and the existing Nix protocol
  implementation where possible.
- Expose an explicitly read-only, authorized lower-store service to guests.
- Audit every enabled operation, including indirect access through NAR
  export, metadata queries, and root management.
- Enforce authorized store views in virtio-fs as well as metadata service.
  Directory filtering alone is insufficient: inode-based operations and
  DAX mapping requests must enforce the same view.
- Keep guest-private writes in the private upper store.

Evaluate per-VM or per-trust-domain isolated virtio-fs workers using the same
executable. Document which guest RAM, descriptors, cache files, and storage
services each worker can access. A compromised worker must not gain fleet-wide
authority merely because storage is shared.

### Metadata indexes

- Use immutable, versioned generations with explicit leases.
- New sessions may select a new generation while existing sessions retain
  stable inode identities.
- Do not replace an active session's inode namespace without a separately
  designed and tested migration mechanism.
- Account for retained generations and set resource limits.
- Separate shared metadata representation from authorization so global
  indexing does not grant global visibility.

### Sharing policy

- Continue supporting authenticated in-NAR fsmeta declarations.
- Add operator-controlled policy for stock cached closures without requiring
  package rebuilds.
- Define precedence, explicit denials, policy versioning, and trust-domain
  sharing boundaries.
- Treat package names, ELF detection, and crypto-package exclusions as
  heuristics, not proofs of side-channel safety.
- Provide inspection showing why each file is eligible or excluded and
  which policy/index generation supplied the decision.
- Keep dax=always an explicit mode with documented implications.

### Ingestion and reclamation

- Provide closure ingestion without shell JSON transformations.
- Validate imported content and trust/signature policy where applicable.
- Model roots for prepared artifacts, running sessions, active ingestion,
  retained generations, and administrative pins.
- Implement reclamation using storage APIs whose deletion and consistency
  semantics have been established.
- Coordinate GC with concurrent reads, ingestion, DAX materialization, open
  descriptors, and live guest mappings.
- Report reclaimable disk bytes separately from memory pinned by mappings.
- Add cache budgets, backpressure, and deterministic recovery from partial
  materialization or interrupted GC.

## Milestone 4: Consolidate the VMM and Complete ARM64 Support

Use the crosvm executable as the VMM foundation. Keep SuperVM additions
focused; do not assume crosvm exposes a stable embeddable VMM library.

Separate guest execution from Nix evaluation/building and fleet service
management. Thin client commands and NixOS/systemd units may provide these
operations while the VMM owns one VM's execution and control.

### Portable sealing and memory layout

Design and document a versioned seal protocol for both architectures before
replacing the existing transport.

Compare practical transport/discovery options, including MMIO, and specify:

- Device discovery, ordering, readiness, request, completion, and timeout.
- How all vCPUs are stopped during the transition.
- Host and KVM protection of every selected range.
- Which device/backend write paths are excluded.
- Failures before, during, and after a partial seal.
- Kernel image/range-manifest pairing and policy validation.

For ARM64, derive ranges from the actual selected boot path, kernel image,
load address, and page granularity. Validate FDT memory descriptions and
reserved/device regions after RAM splitting.

Audit architecture-specific text modification, alternatives, CPU hotplug,
mitigations, tracing, static calls/keys, and other runtime patching before
selecting immutable ranges. Do not assume copying the x86 kernel configuration
establishes ARM64 correctness.

### Device isolation

Resolve the private-RAM/sandbox constraint at the memory ownership and
process-boundary level. MADV_DONTFORK and descriptorless mappings require
more than seccomp changes.

Restore sandboxing for the supported configuration where feasible. If a
remaining architectural constraint prevents it, document the exact gap and
proposed solution before calling the system production-ready.

Test malicious descriptor chains referencing private/sealed GPAs. Fail the
offending VM or connection safely without terminating unrelated VMs or the
shared daemon.

### Lifecycle and resources

- Use crosvm control mechanisms and explicit process ownership.
- Remove shell PID heuristics and /proc orphan scanning as lifecycle authority.
- Provide stable lifecycle, status, console, and statistics interfaces.
- Configure RAM, vCPUs, state-volume capacity, and network attachment.
- Use cgroup v2 accounting and limits, documenting shared-page charging.
- Evaluate crosvm's dontcache block option for private state volumes.
  Probe actual support and measure memory, latency, and throughput before
  making it a default.
- Keep networking scope modest initially: support a clear existing TAP/bridge
  attachment path before adding another managed networking subsystem.

Retire microvm.nix runtime dependencies only when their required behavior has
a tested replacement.

## Milestone 5: Release Gates and Migration

Build tests alongside each milestone, including:

- Unit/property/fuzz tests for parsers, index validation, range calculations,
  authorization, protocol messages, and lifecycle state transitions.
- Native KVM integration tests on x86_64 and ARM64.
- Negative sealing, malformed descriptor, unauthorized inode/path, and
  read-only Nix protocol tests.
- Concurrent ingestion, launch, shutdown, index generation, and GC tests.
- Recovery after worker, daemon, or VMM termination.
- Supported host/guest page-size combinations.
- Heterogeneous active-workload benchmarks in realistic policy mode, with
  dax=always reported separately.

Measure whole-deployment memory with shared pages counted once, plus private
per-VM overhead, CPU cost, boot/readiness latency, and workload latency.
Distinguish cold/warm caches and KSM convergence from steady state.

Successful cross-compilation or emulated boot does not substitute for native
KVM sharing/isolation tests. Report unavailable hardware as an unvalidated
release gate.

Define migration for existing prepared guests, state images, storage layouts,
policy files, and index formats. Test rollback where data formats permit it.

## Working Method and Deliverables

- Inspect current state before editing; preserve unrelated changes.
- Start with the Milestone 0 audit and concrete rebase plan.
- Keep commits small and separate upstream patches from composition changes.
- Establish a working baseline before replacing runtime components.
- Advance through tested vertical slices rather than one large rewrite.
- Flag findings that change security guarantees, component boundaries,
  storage compatibility, or architecture support before committing to them.
- Do not add unrelated product features while completing these milestones.

For each completed milestone provide:

1. What changed and which prototype mechanisms it replaces.
2. Exact source revisions and patch/dependency changes.
3. Tests and measurements performed, with reproducible commands.
4. Remaining limitations and the next bounded implementation step.

The final result should be straightforward to build, deploy, inspect, update,
and recover: one coherent crosvm-based VMM, one coherent Snix tool/daemon,
and thin declarative integration around their documented contract.
