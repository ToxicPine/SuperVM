# Kernel image ranges

This package derives page-aligned immutable core kernel text ranges from the
exact `vmlinux`, `System.map`, and effective kernel configuration produced by
`guestKernel`. Its output contains `$out/ranges.json` and an exact
`$out/kernel-image` symlink to the `vmlinux` ELF64 image described by that map.

The derivation does not alter or hook the kernel build. It consumes the normal
build outputs afterward and fails unless it can verify the direct ELF64 boot
layout and the selected immutable-text guest-kernel policy:

- the image is a little-endian ELF64 `vmlinux` for x86-64 with load segments at
  or above crosvm's minimum kernel load address (`0x200000`) and an entry
  point inside a physical `PT_LOAD` segment;
- every emitted page belongs to core kernel text (`_text.._etext`) in a
  non-writable executable `PT_LOAD` segment;
- runtime static-call trampolines (`__static_call_text_start..__static_call_text_end`)
  are excluded so they remain writable outside the sealed ranges;
- `.rodata` is deliberately not inferred immutable from ELF permissions alone
  and is excluded;
- `CONFIG_SUPERVM_BOOT_SEAL=y`, `CONFIG_STRICT_KERNEL_RWX=y`, and
  `CONFIG_RANDOMIZE_BASE=n` are enforced; and
- runtime text patching (`JUMP_LABEL`, `HAVE_STATIC_CALL_INLINE`,
  `CALL_THUNKS`, `FTRACE`, `KPROBES`, `KGDB`, `BPF_JIT`, `LIVEPATCH`, `KEXEC`,
  `KEXEC_FILE`, `HIBERNATION`) is disabled.

At boot, crosvm maps the emitted ranges as private anonymous memory that stays
writable and **not** KSM-eligible while the kernel initializes. After
`mark_readonly()` and before userspace starts, the patched guest kernel
requests a one-way seal from crosvm. Only after crosvm stops all vCPUs, flips
the KVM slots to `KVM_MEM_READONLY`, and `mprotect(PROT_READ)`s the host
mappings does it apply `MADV_MERGEABLE`.

Consumers must boot the sibling `kernel-image` (`vmlinux`) when applying
`ranges.json`. That pairing belongs in the launcher: the crosvm range-map
interface remains generic and deliberately does not interpret Linux ELF
metadata.
