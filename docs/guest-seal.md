# Guest-reported boot sealing

Run `crosvm run --private-ram-seal` with a seal-capable kernel. The
x86_64 ELF and ARM64 Image use the same kernel report code and VMM
transition. x86_64 excludes its runtime static-call trampolines. ARM64
reports the complete pages between `_stext` and `_etext`, using the
physical placement known by the running kernel. Native ARM64 validation
remains open.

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
1–64. A report can select up to 64 MiB in total. Ranges must
be ordered, disjoint, nonempty and page-aligned. A seal
range must fit within one ordinary RAM region. x86 delivers 32-bit words
over port I/O. ARM64 uses an MMIO aperture advertised in the direct kernel
command line as `supervm_seal_mmio=0x…`. Only the boot device's internal
control channel can initiate sealing.

## Optional KSM for trusted guests

Use `--private-ram-mergeable` to trust the guest's seal report as the
selection for KSM. The VMM uses the same direct-boot kernel and sealing
transition. After the host and KVM have enforced read-only access and
the old shared backing has been cleared, it applies `MADV_MERGEABLE`
only to the sealed ranges. It then starts deferred devices and resumes
the VM. A failed KSM setup terminates the VM.

Read-only enforcement blocks writes and write-triggered KSM
copy-on-write through protected paths. Page equality, timing and cache
side channels remain possible. Use seal-only mode for guests whose
selection the operator does not trust. Actual merging requires the
host scanner. Native ARM64 validation remains open.

## Kernel text policy

Both profiles disable jump labels, ftrace, kprobes, and KGDB for
the immutable text configuration. ARM64 also disables CFI static-call
patch sites and in-guest KVM. Its boot alternatives run during CPU
capability setup, before the seal hook. Later CPU bring-up verifies the
finalized system capabilities. Module alternatives operate on module
text outside the reported interval.

## Run the shared fixture

On native Linux with KVM, Nix and Python 3, build the fixture and VMM.
Install DTC's `fdtget` for the ARM64 device tree check.

```sh
fixture=$(nix build --no-link --print-out-paths --impure --expr '
  (builtins.getFlake ("path:" + toString ./.)).lib.supervm.sealFixtureFor builtins.currentSystem')
vmm=$(nix build --no-link --print-out-paths .#vmm)
CROSVM="$vmm/bin/crosvm" bash tests/native-seal.sh "$fixture" ./seal-evidence
# With the host KSM scanner already enabled:
CROSVM="$vmm/bin/crosvm" bash tests/native-seal.sh --ksm "$fixture" ./ksm-evidence
```

The runner checks that private mappings are absent before boot and that
the guest confirms a read-only seal before userspace. In KSM mode it
boots two guests together and checks for merged bytes in each guest's
sealed mappings. The ARM64 run also checks the core text interval and
the MMIO aperture against the DTB.
See [native x86 evidence](native-x86-validation.md).

The configured Linux 7.1.5 seal hook compiled for both architectures on
the IdeaPad. Reproduce the native x86_64 and cross ARM64 object builds:

```sh
nix build --no-link --print-out-paths --impure --file tests/seal-hook-build.nix
```
