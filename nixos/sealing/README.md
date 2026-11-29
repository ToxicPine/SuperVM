# Seal-capable kernels

A seal-capable boot kernel carries its candidate RAM placement in a
bounded host-only trailer. Both loaders take the same artifact; no JSON
sidecar goes to the operator. See the [VMM contract](../../docs/guest-seal.md)
for the format, validation, and one-way transition.

- The x86 packer derives whole core-text pages from the kernel build's ELF
  load segments and symbols. It excludes static-call trampolines and
  does not treat all ELF read-only data as immutable. It checks the
  expected kernel config, including disabled KASLR and runtime text
  patching options, before packing the artifact.
- The ARM64 fixture packs one dedicated page, using the Image header
  text offset, the matching ELF symbol, and the chosen FDT/boot
  placement. It does not claim that ARM64 kernel text is immutable.
- `image.py KERNEL` extracts the layout for diagnostics or test evidence.
  It is not needed to launch a packaged kernel.
