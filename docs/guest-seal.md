# Guest-reported sealing: VMM contract

The guest reports the ranges it wants frozen. The report does not require
a content hash or proof that the contents are executable. The VMM owns
the write-protection guarantee. In particular, it never opts a range
into KSM merely because the guest promised not to write it.

The experimental x86 implementation consumes the report through a port
I/O device. An operator-provided map provisions the private candidate
slots before boot; the guest chooses which whole slots to freeze. The
launcher currently derives that map from the kernel range artifact, but
crosvm does not compare the reported pages' contents with the artifact.
ARM64 has an experimental VMM-only MMIO transport; no guest uses it yet.

## Candidate memory and policy

The VMM must authoritatively know which RAM can be protected. Start with
dedicated candidate RAM outside the memory exported to devices, with
stable GPAs and a documented boot placement contract. The guest chooses
which complete protection units in that arena to seal. Do not accept
arbitrary ordinary RAM: existing exports may retain writable aliases or
pin memory even after a KVM slot is changed. Sealing a subrange of an
exported slot is not a valid way to revoke those aliases. A dedicated
arena is a memory ownership boundary, not an assertion about its bytes.

Make KSM a host opt-in for guest-selected pages. Read-only enforcement
prevents guest-triggered copy-on-write on merged pages; it does not
establish the contents before sealing or eliminate equality, timing, or
cache side channels. In ordinary Linux KSM, disabling KSM on an untrusted
guest's candidate pages is distinct from isolating an enabled guest into
a trust-domain deduplication pool; do not promise the latter.

## Transition

Use an architecture-neutral report format, with a version, bounded count
and fixed-width GPA/length fields. Take a private snapshot of the report
once writers to its source are excluded. Reject overflow, noncanonical
ranges, overlap, zero lengths, alignment mismatches, unowned or exported
units, and reservations that exceed the VM's configured limit before
changing any slot. Define a single protection granularity valid for the
host mappings, KVM, and guest page size; unsupported combinations fail
before enabling the feature.

1. Quiesce all vCPUs and exclude device DMA, backend writes, discard,
   balloon reporting, host mapping aliases, and restore/migration writes.
2. Validate the immutable report against the VMM's actual RAM layout.
3. Apply KVM read-only protection and host read-only protection to every
   selected unit. Verify that no bypass path is left writable.
4. Only after all protections succeed, mark selected units eligible for
   KSM if host policy permits. Resume only after the transition finishes.

A malformed report must not turn on sharing. A failure after applying
any protection is fatal to that VM, not a reason to resume it partially
protected. No unseal or mutable reconfiguration in the first ABI. Snix
is not involved in the report, validation, protection, or KSM policy.

The first implementation gate is a disposable native guest that reports
a known bounded arena, then checks read-only slot and host protections and
nonzero KSM accounting. Also verify that a rejected report changes no KSM
eligibility. Prove device exclusion for the selected arena independently;
the current x86 unsandboxed layout is not evidence of ARM64 parity.

### Report v1 encoding

The parser added by crosvm patch 0009 accepts an eight-byte header
(`u32 version = 1`, `u32 count`), followed by exactly `count` pairs
of `u64 GPA, u64 length`, all little-endian. Reports contain 1–64
ascending, disjoint ranges. Addresses and lengths must be multiples of
the caller-supplied protection unit; every range must fit the single
host-supplied candidate arena. This parser does not establish that the
arena is private or that the requested units correspond to protectable
KVM slots. The VMM must establish both before calling it in a live path.

The parser is test-only until the transport and arena are wired. Three
standalone Rust tests passed on Apple Silicon; no guest report was sent
to a running VM.

Patch 0010 adds slot resolution. A report can span adjacent private slots,
but cannot cut one, bridge a gap, or select a slot absent from the VMM's
private inventory. This is deliberately not dynamic KVM slot splitting:
the inventory must contain slots whose host mappings and write paths can
be protected independently. The four standalone tests now include partial
slots, gaps, overlapping inventory, and a valid strict subset.

Patch 0011 makes the live KVM path use one slot selection for KVM
read-only registration, host protection, and KSM advice. The host mapping
helper validates every index before changing any mapping and can protect a
strict subset. The existing x86 trigger still selects all preconfigured
private slots, not a guest-reported subset. Native regression test:
`cargo test -p vm_memory host_seal_preflights_all_indices_and_protects_only_selected_slots`.

Patch 0012 adds test-only transport staging for consecutive four-byte
little-endian writes. Its fixed 1,032-byte buffer lives in the VMM, not in
guest RAM. An invalid write or any submission consumes the staging
instance; there is no retry that could turn a rejected request into a
successful seal. This does not allocate device addresses or expose a live
guest endpoint. Five standalone parser, slot, and staging tests passed.

Patch 0013 makes the hypervisor take explicit private slot indices and
a separate host KSM decision. It rejects empty, unordered, unknown or
non-private selections before any KVM mutation. The current x86 control
caller still passes its configured private slots with KSM enabled; report
transport has not been connected to that caller.

Patch 0014 wires report v1 to the experimental x86 I/O device. Write
each four-byte word to 0x5054, then write 0x53564d11 to 0x5050 to
submit; poll status at 0x5050. The device resolves its host-owned copy
against whole private slots and passes only those indices to the
vCPU-stop transition. An invalid report terminates that VM; staging
words precludes falling back to the old signal. The existing kernel
still uses the old signal until its reporting patch is updated. This
device has not yet been compiled or exercised on Linux.

The x86 guest kernel patch now emits report v1 after initialization.
It derives core text pages from live linker symbols, excludes pages
containing static-call trampolines, and translates the selected ranges
with the kernel image's runtime physical mapping. The artifact still
defines private candidate slots for the current launcher. The guest
does not retry the legacy signal. Patch syntax and x86_64 kernel
derivation evaluation passed; Linux compilation and native boot
remain unverified.

Patch 0015 removes the old seal-all command. The report-ready status is
now 0x53564d10, and the guest kernel checks it before sending any
words. Mixed old/new kernel and VMM combinations fail during the
handshake instead of sealing a different set of pages.

The reporting kernel rejects sealing with guest read-only protections
disabled and fails after five seconds of guest monotonic time if the
VMM continues to report pending. This is a guest liveness check, not a
host watchdog: a VMM that never resumes a stopped vCPU must be handled
by host lifecycle supervision.

For a native strict-subset fixture, use
`awk -v expected_writable_kib=N -v expected_sealed_kib=M -f tests/sealed-smaps.awk /proc/PID/smaps`
after KSM converges, substituting the actual unselected and selected
host mapping sizes. The check rejects KSM advice or accounting on
writable private VMAs. It does not replace the KVM write-rejection
test. The synthetic checker suite is `bash tests/sealed-smaps-test.sh`.

Patch 0016 adds `--private-ram-seal` for direct x86 boot without KSM.
It requires a private RAM map and is mutually exclusive with
`--private-ram-mergeable`, which opts the selected slots into KSM after
protection. Both modes require the same guest report; the guest cannot
choose KSM policy.

For `--private-ram-seal`, pass `-v expect_ksm=0` to the smaps checker.
It then requires read-only selected VMAs with neither mergeable flags
nor KSM accounting. Both checker modes require Size, KSM and VmFlags
fields for every private VMA so incomplete snapshots cannot pass.

To check the pre-seal half of the transition, capture the VMM's smaps at a
known pre-report barrier and run
`awk -v phase=preseal -v expected_writable_kib=N -f tests/sealed-smaps.awk SNAPSHOT`.
This requires the entire expected private footprint to be writable, with
no KSM advice or accounting. Then run the sealed checker against a second
snapshot from the same VM after completion. A timing-based sample without
a known barrier does not prove the pre-seal invariant.

For the manual x86 seal-only recipe, add crosvm's `--suspended-vcpus`
flag and keep its log visible. Before anyone resumes it, run
`bash tests/native-seal-transition.sh PID SOCKET SEALED_KIB UNSELECTED_KIB NEW_EVIDENCE_DIR seal-only`
from another host terminal. Use the expected sizes from the fixture,
not the observed snapshot. The script asserts the pre-seal baseline,
resumes through crosvm's control socket, and captures the read-only
state after you confirm the seal-completion log. Both snapshots are saved.
This checks host mappings only, not write rejection in KVM or KSM merging.
Native execution has not been verified here.

For an explicitly merge-enabled fixture, start crosvm with
`--private-ram-mergeable` instead of `--private-ram-seal`, and pass `ksm`
as the final test argument. The test requires that the host scanner is
already running and does not change its configuration. Capture evidence
for both compatible guests after convergence. Positive KSM accounting
proves that the tested private VMAs have merged pages, but does not
identify which process shares those pages.

The boot descriptor records the x86 profile's 4 KiB host and guest page
requirements, and the 64 KiB allocation unit when DAX is enabled.
The ARM64 development kernel selects 4 KiB guest pages explicitly, but
its required host page-size field remains null until native combinations
are qualified. Null does not mean that every size is supported. Neither
descriptor is evidence that a native gate passed.

On either native Linux architecture, `bash tests/native-boot-bundle.sh`
realizes and checks the no-DAX boot bundle. On ARM64 it uses the explicit
development-only build API and requires no sealing ranges in the result.
This gate is separate from boot and does not require KVM. Its Linux runs
remain unverified here.

The seal parser's protection unit now accounts for host mapping, guest
protection and KVM slot granules. It takes the maximum of the three
power-of-two units for arithmetic alignment. That calculation does not
make a mixed-page configuration supported; transports and native gates
still need to establish compatibility separately.

The x86 sealing device snapshots and validates its private-slot inventory
before exposing readiness. That same inventory installs write traps and
resolves the later guest report. An empty, overlapping, or misaligned
inventory fails startup; it is not deferred until the guest submits.

The host private-RAM map is an operator input, separate from the guest
report. crosvm reads at most 64 KiB plus one overflow byte and rejects
more than 1024 candidate ranges before sorting or splitting RAM. These
are parser bounds, not a promise that KVM can install that many slots.

The crosvm control loop accepts a seal-transition request only on the
boot device's dedicated in-process tube. The public VM control socket
and ordinary device control tubes cannot request the transition, and
the dedicated tube rejects other VM commands. This keeps slot and KSM
selection on the guest-report path. Native control-loop validation is
still required.

crosvm now gives the seal transition a single five-second deadline for
collecting vCPU state acknowledgements before and after requesting
suspension. A missing acknowledgement terminates that VM without
starting the protection change. This is not a watchdog for a blocked
KVM or host memory syscall, or for VM startup before the seal request.

### Adjacent slots and ARM64 direct boot

Patch 0024 keeps adjacent host-map entries as separate protection slots.
A guest can now select one of two adjacent slots without freezing the
other. The guest-visible physical RAM remains contiguous: the pinned
crosvm FDT builder merges adjacent RAM regions when emitting `/memory/reg`.
The regression test checks real guest-memory backing, selection of only
the second slot, and the FDT entry. Run it in the applied crosvm source
checkout on Linux with:

```sh
cargo test --locked -p crosvm --bin crosvm adjacent_ranges_keep_independent_slots
```

A host map should use one entry per independently protectable unit, not
one entry per guest page. Preserving boundaries can consume more KVM
slots; the existing startup slot-budget check still applies.

The pinned ARM64 direct-boot path starts RAM at `0x80000000`. It chooses
the kernel base based on FDT placement and dispatches to ELF or arm64
Image loaders, so a fixture must use the actual loaded image span, not
an x86 range file or a single presumed Image offset. Next, establish a
4 KiB host/guest development fixture with a dedicated MMIO aperture
reserved by the architecture layout, discoverable by an FDT node, and
outside all RAM and existing devices. Reuse report v1 without changing
its byte format. Before enabling sharing, verify the actual loaded GPAs,
FDT reservations, runtime text mutability, and KVM/host write protection
on native ARM64. Passing the FDT regression alone proves none of these.

Before wiring the ARM64 seal device, run the transport-independent KVM
slot transition test from the applied crosvm source on native Linux:

```sh
cargo test --locked -p hypervisor --test boot_memory_seal
```

This exercises deletion and read-only re-registration of one of two
adjacent private slots, retaining the original bytes and leaving the
other host mapping writable. It deliberately creates no vCPU and
disables KSM. It does not prove the behavior of guest writes, vCPU
quiescence, the ARM64 MMIO transport, or page merging.

The ARM64 Image loader fixture checks the entry address, inclusive
loaded span, and bytes on both sides of a shared/private/shared layout
at the direct-boot RAM base. Run on Linux in the applied source with
`cargo test --locked -p kernel_loader load_arm64_image_across_private_slot_boundaries`.
It exercises the uncompressed Image loader without KVM, not the booted
kernel, compressed or ELF paths, or FDT placement.

Patch 0027 adds the VMM side of an explicit ARM64 `--private-ram-seal`
fixture. It reserves a 4 KiB aperture from the architecture's platform
MMIO pool before building devices and passes the address to the directly
booted kernel as `supervm_seal_mmio=0x...`. This is development discovery,
not an FDT binding. The little-endian 32-bit registers are status/submit
at offset 0 and report words at offset 4, with the same values as x86.
The fixture requires a 4 KiB host and is intended for a 4 KiB guest.
ARM64 KSM mode is rejected. The current guest has no ARM64 reporter, so
this is not a boot-sealing profile and no release outputs are enabled.

The ARM64 development kernel now includes an opt-in reporter for a
single, dedicated, page-aligned const data page. It does **not** report
kernel text. Without the VMM's MMIO parameter the reporter is inert.
With the parameter it requires guest read-only protections, submits the
page's runtime physical address and waits for completion before userspace.

To construct the native fixture, boot the exact matching uncompressed
Image with `nokaslr`, derive the page's Image-relative offset from the
matching vmlinux (`supervm_fixture_page` minus the Image start symbol),
and add that offset to the actual Image load address. Provision exactly
that page in the VMM's private map. Verify the resulting GPA against the
guest's logged seal GPA; do not substitute a linked virtual address or
assume that Image and ELF placement are identical. A mismatched map
must not broaden the selected ranges. Bundle generation does not yet
automate this fixture map, and the ARM64 development bundle still
defaults to no sealing.

For the pinned crosvm end-of-RAM FDT placement, generate the fixture
map with the matching build's uncompressed Image and unstripped vmlinux:

```sh
python3 nixos/kernel-image-ranges/arm64-fixture-map.py Image vmlinux \
  --payload-base 0x80000000 > arm64-private-map.json
```

Pass the map to crosvm with `--fdt-position end --private-ram-map
arm64-private-map.json --private-ram-seal --disable-sandbox` in a
disposable trusted development VM. The generator adds the Image
header's text offset and checks for the complete fixture page at the
symbol-derived file offset. This check catches placement mistakes; it
does not authenticate the artifacts. The synthetic test is
`python3 tests/arm64-fixture-map.py`.

Start that ARM64 VM with `--suspended-vcpus`, a crosvm control socket,
and a fresh serial log. On the native host run:

```sh
ARM64_GUEST_LOG=guest.log ARM64_PRIVATE_MAP=arm64-private-map.json \
  bash tests/native-seal-transition.sh PID SOCKET 4 0 NEW_EVIDENCE_DIR seal-only
```

The test snapshots the same process before and after resume. It requires
the guest to confirm the exact provisioned GPA within two minutes and
verifies that the single host VMA became read-only without KSM advice.
It does not attempt guest writes or establish ARM64 KSM parity.

`bash tests/guest-kernel-patches.sh` checks both guest seal patches
against the Linux source selected by the pinned Nixpkgs input. It can
run without a Linux builder and is also part of the native boot-bundle
gate. Both patches applied in check mode to Linux 7.1.5; this does not
compile either kernel or validate the hardware transition.

To build the Image and its matching private map as a single development
artifact on native ARM64 Linux:

```sh
fixture=$(nix build --no-link --print-out-paths --impure --expr '
  (builtins.getFlake ("path:" + toString ./.)).lib.supervm.arm64SealFixture')
```

Use `"$fixture/kernel"` and `"$fixture/private-map.json"` together with
`--fdt-position end` and `nokaslr`. The artifact deliberately stays out
of release outputs. Derivation evaluation and the map generator's
synthetic tests passed; the artifact still needs a native build and boot.

The fixture artifact also ships a minimal initramfs with a static
BusyBox and an init that confirms userspace was reached. With the
standalone patched crosvm on `PATH`, run the complete native fixture:

```sh
bash tests/native-arm64-seal.sh "$fixture" ./arm64-seal-evidence
```

The harness boots directly on KVM with no Snix, writable disk, or network.
It records the guest DTB, crosvm and serial logs, private map, and before
and after RAM mapping snapshots. It checks both the seal confirmation
at the expected GPA and that init runs afterward. It intentionally
uses the development-only unsandboxed private-RAM mode and checks no
KSM behavior beyond the absence of merge eligibility. Neither the
initramfs nor this harness is required by the release boot profile.

The standalone harness needs `fdtget` from dtc. Its geometry check
requires contiguous advertised RAM despite the private slot split, and
requires the seal aperture to be page-aligned in platform MMIO, outside
RAM. The check does not audit every DTB reservation or device.
