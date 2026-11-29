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
field ordering. Historical patch 0029 addressed that. The next build compiled the
binary but failed compiling the test binary: the FDT assertion depended
on the ARM64-only `cros_fdt` crate on x86_64. Historical patch 0030 gated that assertion
to ARM64 and leaves the cross-architecture slot-inventory test in place.
These are build results, not VM results.

### Storage-independent seal test

Build the seal kernel and minimal initrd as one fixture. The runner
starts a disposable two-vCPU VM.

```sh
fixture=$(nix build --no-link --print-out-paths --impure --expr '
  (builtins.getFlake ("path:" + toString ./.)).lib.supervm.sealFixtureFor "x86_64-linux"')
vmm=$(nix build --no-link --print-out-paths .#vmm)
CROSVM="$vmm/bin/crosvm" bash tests/native-seal.sh "$fixture" ./x86-seal-evidence
```

The test starts with vCPUs suspended, captures labeled host mapping
permissions before and after the guest's seal acknowledgement, checks that
private mappings only appear at sealing, and requires the fixture to
reach userspace. It does not start networking, a writable
guest disk, or a Snix endpoint. It explicitly selects seal-only mode,
so neither passing this test nor an accessible KVM device demonstrates
KSM merging, virtio-fs DAX, or device isolation. The full two-component
boot remains a separate test described in the [manual handoff](manual-metadata.md).

## IdeaPad results (2026-11-29)

- The native component gate passed after historical Snix patch 0111. It built both
  root packages, exercised the crosvm-to-Snix control handshake, tested
  scoped metadata with a Nix client, and verified ingestion, indexing,
  readiness and worker shutdown. Before 0111, a readiness-file collision
  hung in the vhost-user backend destructor because its queue thread had
  no exit notifier. The regression test now bounds that failure path.
- The no-DAX x86_64 boot bundle was realized with Linux 7.1.5. That run
  predated the move from a range sidecar to a self-contained kernel.
- With two vCPUs the patched kernel confirmed sealing and reached the
  fixture initramfs. The host mapping footprint stayed at 15,912 KiB,
  going from writable/non-mergeable to read-only/non-mergeable. KSM
  accounted 0 KiB, as expected for seal-only mode.
- The host kernel had `CONFIG_ANON_VMA_NAME` disabled. This run used
  `SUPERVM_SEAL_VMAS=unnamed-dontfork` with the storage-independent
  fixture, keeping raw smaps alongside the filtered check inputs. This
  verifies the seal transition and guest progress, not VMA-label accounting.

### Direct guest without microvm.nix

The replacement no-DAX NixOS guest booted on the same IdeaPad with the
packaged crosvm and Snix binaries. The guest mounted the first ext4 disk
at `/data`, the scoped virtio-fs lower store read-only with `dax=never`,
and the merged Nix store as OverlayFS. It authenticated to the Snix
metadata endpoint over vsock, queried its system closure, rejected a
same-digest path alias, and added a file to its private writable store.
After a clean power-off and a second boot using the same state image,
the local Nix daemon still recognized the path and returned the same
file bytes. Both VMM runs exited successfully. Both emitted a
virtio-fs short-response warning on shutdown; broader shutdown and
FORGET validation remain separate work. KSM was disabled; these were
seal-only boots.

To repeat, use the [manual boot procedure](manual-metadata.md) with a
disposable state image and run `bash tests/native-guest-smoke.sh never`
inside the guest. To check private upper-store persistence separately, run:

```sh
printf supervm-persistence > /tmp/svm-probe
nix --extra-experimental-features nix-command store add-path /tmp/svm-probe
```

Record the printed path, shut the guest down normally, boot again with the
same state image, and check both `nix path-info` and the file contents.
Use no public network attachment with the development guest's root console.

Guest DAX mappings, KSM merging, worker isolation, and ARM64 hardware
parity are still separate gates.

### Self-contained seal kernel

The consolidated VMM rebuilt on the IdeaPad and booted the self-contained
x86 kernel without `--private-ram-map`. The no-DAX bundle contained no
range sidecar. The two-vCPU fixture again sealed 15,912 KiB read-only
with KSM disabled and reached userspace. The unnamed-VMA check was used
because this host does not label anonymous VMAs.

The patch consolidation was checked by applying the old and new stacks
to the same upstream revisions and comparing their Git trees. Including
the embedded seal change, both VMM series produced
`24ec25f3183cbb4ac1b89376eb833898062273cb`; both Snix series produced
`0b05e0da36847d5306ce9ae7970f99a3e4d92afa`. The ARM64 bundle and fixture
evaluate, but no native ARM64 seal run was performed.

### Guest-reported remap

The IdeaPad built and ran the first deferred-sealing prototype. With two
vCPUs and the unwrapped x86_64 ELF, the fixture reached the seal report
without a private RAM mapping at startup. That run stopped at the generic
device-suspend path because the seal device has no suspend handler. The
full NixOS boot stopped earlier in the built-in virtio block driver's
partition scan, while the queues were still held.

The follow-up starts deferred queues with a dedicated device command and
preserves platform KVM slots during RAM splitting. The standalone
fixture passed on the IdeaPad with crosvm from `dd10df3` and the original
x86 guest reporter. Its two vCPUs entered userspace. Host accounting
showed 0 KiB private boot RAM before resume and 15,912 KiB read-only
private RAM after sealing, with 0 KiB KSM.

A second KVM fixture boot used a Snix virtio-fs endpoint scoped to one
store path. The VMM logged read-only protection before sending the
memory table and omitted the sealed region from that table. The guest
mounted the endpoint with `dax=never` and read the expected bytes.

### Guest-reported KSM

The IdeaPad built crosvm from `0385f0c` and passed 106 crosvm unit tests.
The native fixture used the unwrapped Linux 7.1.5 x86_64 ELF with the
original guest reporter. Seal-only mode protected 15,912 KiB with zero
KSM accounting. Two simultaneous KSM-mode boots each started with zero
private boot RAM and reached userspace with 15,912 KiB of private,
read-only boot RAM. Each process accounted for 15,888 KiB as KSM in
that mapping. The scanner was enabled for the pair run and restored to
off afterward. The host used Linux 6.18.62 and 4 KiB pages.

Run the same fixture with the host scanner enabled.

```sh
CROSVM="$vmm/bin/crosvm" bash tests/native-seal.sh --ksm "$fixture" ./ksm-evidence
```

The IdeaPad check used `SUPERVM_SEAL_VMAS=unnamed-dontfork` because the
host lacks anonymous VMA names, and supplied `SEALED_KIB=15912` for the
original reporter. The runner normally reads the footprint from the
current guest reporter.

The same VMM passed the scoped Snix virtio-fs fixture in seal-only mode.

### Metadata attachment and CID reuse

On November 29, 2026, the IdeaPad ran the updated fixture on Linux
6.18.62 with 4 KiB host pages and the Linux 7.1.5 x86_64 guest kernel.
The guest sealed, read a scoped file through virtio-fs with `dax=never`,
and completed the initial Nix protocol handshake through the production
relay over vsock. The VMM logged protection before exporting RAM and
omitted the sealed region from the export.

The fixture stopped Snix temporarily, killed crosvm, and attempted to
reserve the same CID on a fresh kernel device. Linux returned
`EADDRINUSE`. After Snix processed the disconnect and exited, the same
CID could be reserved again. The full guest NixOS boot with this
attachment and native ARM64 remain unverified.

```sh
snix=$(nix build --no-link --print-out-paths .#snix)
nix shell --inputs-from path:. nixpkgs#python3 nixpkgs#cpio --command \
  python3 tests/native-seal-fs.py "$vmm/bin/crosvm" "$snix/bin/snix" \
  "$fixture" ./fs-seal-evidence
```
