# Native x86_64 validation

Initial test host: NixOS, Linux 6.18.62 x86_64, 4 KiB host pages,
Determinate Nix 3.24.2 (Nix 2.35.3), 20 logical CPUs and 15 GiB RAM.
The unprivileged launch account opened `/dev/kvm` read/write and
`KVM_GET_API_VERSION` returned 12. Creating an empty VM succeeded, and
KVM advertised read-only memory and 32,764 memslots. The host also exposed
`/dev/vhost-vsock`; the KSM scanner reported `run=0` and was left unchanged.

## Reproduce

Use a clean checkout and run these separately on the native host with Nix,
Python 3, Git and jq available:

```sh
python3 tests/kvm-preflight.py
bash tests/native-components.sh
bash tests/native-boot-bundle.sh
```

The first full crosvm build, at SuperVM `e398727`, failed during compilation:
the rebased SHMEM argument and CID field broke crosvm's compile-time
field ordering. Patch 0029 addresses that. The next build compiled the
binary but failed compiling the test binary: the FDT assertion depended
on the ARM64-only `cros_fdt` crate on x86_64. Patch 0030 gates that assertion
to ARM64 and leaves the cross-architecture slot-inventory test in place.
These are build results, not VM results.

### Storage-independent seal test

Build the no-DAX boot bundle and minimal fixture initrd, then run the
disposable, two-vCPU VM:

```sh
bundle=$(nix build --no-link --print-out-paths --impure --expr '
  let f = builtins.getFlake ("path:" + toString ./.);
  in f.lib.supervm.mkBootArtifacts { system = "x86_64-linux"; daxMode = "never"; }')
ranges=$(dirname "$(readlink -f "$bundle/ranges.json")")
initrd=$(nix build --no-link --print-out-paths --impure --expr '
  (builtins.getFlake ("path:" + toString ./.)).lib.supervm.x86SealFixtureInitrd')
vmm=$(nix build --no-link --print-out-paths .#vmm)
CROSVM="$vmm/bin/crosvm" bash tests/native-x86-seal.sh "$ranges" "$initrd" ./x86-seal-evidence
```

The test starts with vCPUs suspended, captures labeled host mapping
permissions before and after the guest's seal acknowledgement, checks
the exact protected footprint and unchanged VMA addresses, and requires
the fixture to reach userspace. It does not start networking, a writable
guest disk, or a Snix endpoint. It explicitly selects seal-only mode,
so neither passing this test nor an accessible KVM device demonstrates
KSM merging, virtio-fs DAX, or device isolation. The full two-component
boot remains a separate test described in the [manual handoff](manual-metadata.md).

## IdeaPad results (2026-11-29)

- The native component gate passed after Snix patch 0111. It built both
  root packages, exercised the crosvm-to-Snix control handshake, tested
  scoped metadata with a Nix client, and verified ingestion, indexing,
  readiness and worker shutdown. Before 0111, a readiness-file collision
  hung in the vhost-user backend destructor because its queue thread had
  no exit notifier. The regression test now bounds that failure path.
- The no-DAX x86_64 boot bundle was realized with Linux 7.1.5. The bundle
  check follows the bundle symlinks one level to verify that its range
  manifest and kernel link came from the same derivation.
- With two vCPUs the patched kernel confirmed sealing and reached the
  fixture initramfs. The host mapping footprint stayed at 15,912 KiB,
  going from writable/non-mergeable to read-only/non-mergeable. KSM
  accounted 0 KiB, as expected for seal-only mode.
- The host kernel had `CONFIG_ANON_VMA_NAME` disabled. This run used
  `SUPERVM_SEAL_VMAS=unnamed-dontfork` with the storage-independent
  fixture, keeping raw smaps alongside the filtered check inputs. This
  verifies the seal transition and guest progress, not VMA-label accounting.

Native two-component NixOS boot, guest DAX mappings, KSM merging, and ARM64
hardware parity are still separate gates.
