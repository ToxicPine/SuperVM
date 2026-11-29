# Guest-reported boot sealing

Run `crosvm run --private-ram-seal` with a seal-capable kernel. The
ordinary x86_64 bundle contains a direct-boot ELF kernel that reports
core text pages. The ARM64 bundle contains an uncompressed Image that
reports one dedicated read-only test page. It exercises the same VMM
transition. ARM64 kernel-text selection and native ARM64 validation
remain open.

## The transition

1. At boot, crosvm allocates ordinary writable RAM and defers virtio
   queue activation. Drivers can configure their devices during kernel
   initialization. Backend RAM descriptors and vrings are sent at
   activation.
2. After its final boot-time writes, the kernel reports which ranges to
   seal. crosvm validates the report against ordinary RAM, pauses every
   vCPU, and quiesces devices.
3. crosvm copies only the reported bytes to anonymous private backing.
   It replaces the affected RAM layout with read-only KVM slots and
   read-only host mappings for the selected pages. It punches out their
   old copies in the shared backing before handing that backing to any
   worker. The remaining RAM stays writable.
4. Virtio devices activate against the resulting memory table before
   guest execution continues. Sealed regions have no shareable RAM
   descriptor. There is no unseal command. Restarting the VM starts with
   a fresh writable boot.

Malformed or repeated reports, writes through a protected KVM slot, and
partial seal failures terminate the affected VM. The supported boot path
uses KVM and `--disable-sandbox`. Both example profiles use 4 KiB host and
guest pages. The guest must be able to reach the seal without completing
virtio requests. The example loads `virtio_blk` from the initrd because
the driver's partition scan requires I/O during probe. The separate
virtio-fs DAX aperture keeps its existing mapping protocol.

## Wire format

The staged report is `u32 version = 1`, `u32 count`, and exactly `count`
pairs of `u64 GPA, u64 length`, all little-endian. Counts are bounded to
1–64. Seal-only reports can select up to 64 MiB in total. Ranges must
be ordered, disjoint, nonempty and page-aligned. A seal
range must fit within one ordinary RAM region. x86 delivers 32-bit words
over port I/O. ARM64 uses an MMIO aperture advertised in the direct kernel
command line as `supervm_seal_mmio=0x…`. Only the boot device's internal
control channel can initiate sealing.

## Optional x86_64 KSM

The separate `--private-ram-mergeable` mode uses preapproved kernel-text
slots and the same read-only ordering before enabling KSM. The x86_64
layout tool reads the kernel's build configuration and ELF symbols. It
excludes runtime static-call trampoline pages. The ordinary boot bundle
uses the kernel directly. Build a KSM-specific kernel with
`lib.supervm.ksmKernelFor "x86_64-linux"`. On an x86_64 host with the KSM
scanner running, `tests/native-ksm-transition.sh` checks the transition
and sharing accounting for a participating VM.

Read-only enforcement blocks writes and write-triggered KSM
copy-on-write through protected paths. Page equality, timing and cache
side channels remain possible. Native KSM convergence and ARM64 feature
parity are separate release gates.

## Run the shared fixture

On native Linux with KVM, Nix and Python 3, build the fixture and VMM.
Install DTC's `fdtget` for the ARM64 device tree check.

```sh
fixture=$(nix build --no-link --print-out-paths --impure --expr '
  (builtins.getFlake ("path:" + toString ./.)).lib.supervm.sealFixtureFor builtins.currentSystem')
vmm=$(nix build --no-link --print-out-paths .#vmm)
CROSVM="$vmm/bin/crosvm" bash tests/native-seal.sh "$fixture" ./seal-evidence
```

The runner checks that private mappings are absent before boot and that
the guest confirms a read-only seal before userspace. ARM64 also checks
the reported page's location and the MMIO aperture against the DTB.
See [native x86 evidence](native-x86-validation.md).
