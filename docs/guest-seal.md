# Guest-reported boot sealing

The guest reports what it wants frozen; crosvm enforces the freeze. Snix
does not participate. The report is neither a content hash nor permission
to put arbitrary guest RAM into KSM.

## One contract for x86_64 and ARM64

1. Pass a seal-capable kernel artifact to `crosvm run --private-ram-seal`.
   The kernel carries its own candidate layout; there is no separate map to
   pass or pair. The VMM reads the layout from the opened kernel before it
   allocates RAM or shares RAM descriptors with devices.
2. At startup the candidate slots are private anonymous memory, writable
   and not KSM-eligible. They are not exported in vhost-user memory tables.
3. The kernel reports which complete candidate slots to seal. The VMM
   validates the bounded report, suspends all vCPUs, re-registers the chosen
   KVM slots with `KVM_MEM_READONLY`, and protects its mappings with
   `mprotect(PROT_READ)`. It publishes completion only after protection.
4. The transition is one-way. There is no unseal command; restart the VM to
   get fresh writable boot memory. Invalid or repeated reports and partial
   seal failures terminate the offending VM. Unselected slots are not
   sealed or marked mergeable.

`--private-ram-mergeable` uses the same ordering, then opts the sealed
pages into KSM. This additional mode is currently enabled only on x86_64;
ARM64 rejects it explicitly. Read-only protection prevents writes and
copy-on-write through the protected paths, not equality, timing, or cache
side channels. Do not use either profile with mutually untrusted guests
while the private memory path requires `--disable-sandbox`.

The ordinary x86_64 bundle supports the kernel-text seal. The ordinary
ARM64 bundle boots without sealing; the separate ARM64 fixture can report
and seal one dedicated page. This shares the format, command, validation
and state machine, **not** production kernel-text coverage or native
feature parity. ARM64 kernel-text selection requires a boot-placement and
runtime-text-modification audit and native coverage before enabling it.

## Artifact and wire formats

The host-only kernel trailer is layout JSON (64 KiB maximum), its
little-endian u32 byte length, and the eight-byte magic `SVMSEAL1`. The
JSON contains schema version 1, page size, and physical start/length
pairs. It records **candidate placement**, not a signature or a copy of
the guest's actual report. The raw ARM64 loader excludes the trailer from
guest memory; the x86 ELF loader loads segment extents rather than the
file tail. Missing or malformed metadata fails an explicitly sealed
launch. An expert may still supply `--private-ram-map` to override
placement; normal bundle boots do not use it.

The guest report has an eight-byte header (`u32 version = 1`, `u32 count`)
followed by exactly `count` pairs of `u64 GPA, u64 length`, all
little-endian. Counts are bounded to 1–64, and ranges must be ordered,
disjoint, non-empty, and aligned to the configured protection unit.
A report can span adjacent complete slots but cannot cut into a slot or
cross a hole. The VMM checks the private slot inventory and KVM limit
before exposing readiness. It never selects ordinary RAM for merging.

Both architectures use the same status and one-shot report staging. x86
delivers 32-bit words by port I/O; ARM64 delivers them to an MMIO aperture
advertised as `supervm_seal_mmio=0x…` in the direct kernel command line.
Only the boot device's in-process control channel can initiate sealing.
The public VM control socket has no seal/unseal operation. The vCPU
acknowledgement phase is bounded; this is not a watchdog for blocked KVM
or host memory syscalls.

## Validation

- [Native x86 evidence](native-x86-validation.md) covers the seal-only
  transition and direct guest boot. KSM and actual guest DAX mapping
  evidence are separate.
- The fixture seal profiles use 4 KiB host and guest pages. Arithmetic
  alignment checks alone do not qualify any additional page-size pair.
- On x86_64 run `tests/native-x86-seal.sh` with the bundled kernel and
  the fixture initrd. It samples the same VMM before resume and after the
  guest confirms sealing.
- On ARM64 build the fixture on a native Linux builder, then run it with
  the packaged VMM and DTC's `fdtget` available:

  ```sh
  nix build --impure --out-link arm64-fixture --expr '
    (builtins.getFlake ("path:" + toString ./.)).lib.supervm.arm64SealFixture'
  CROSVM="$(nix build --no-link --print-out-paths .#vmm)/bin/crosvm" \
    bash tests/native-arm64-seal.sh arm64-fixture ./arm64-seal-evidence
  ```

  This requires the guest to confirm the expected GPA, checks the FDT and
  verifies that the fixture reached userspace, not ARM64 KSM or DAX.
- In the patched crosvm source, `cargo test --locked -p hypervisor --test
  boot_memory_seal` checks the KVM slot operation without running vCPUs.
  `cargo test --locked -p kernel_loader` checks raw Image loading and
  trailer handling without KVM.
