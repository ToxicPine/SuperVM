# Optional x86_64 KSM layout

`emit.py` builds an x86_64 kernel artifact for `--private-ram-mergeable`.
It records the physical placement of whole core-text pages, excluding
runtime static-call trampolines. The host uses the layout to bound which
pages the guest can ask to make KSM-eligible. `image.py KERNEL` reads the
layout back for inspection.

The trailer contains layout JSON, the little-endian u32 JSON size, and
the magic `SVMSEAL1`. Ordinary seal-only boot uses the original kernel
without this trailer. See the [sealing contract](../../../docs/guest-seal.md).
