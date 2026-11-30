# Validation

Recorded 2026-11-29 and 2026-11-30. Native x86 testing used the IdeaPad running
NixOS, host Linux 6.18.62, 4 KiB pages, and a Linux 7.1.5 guest. These results
describe the listed checks, not a claim that every deployment path is validated.

## Verified coverage

- The Linux component suite built crosvm and Snix and passed the Rust checks,
  Nix evaluations, closure import, Nix reads through a closure listener and a
  whole-store listener, rejected writes, worker lifecycle and cache-maintenance
  checks.
- The guest fixture sealed memory before backend export and read Snix files in
  both `dax=never` and `dax=always` modes. The DAX run mapped the expected
  content-addressed tmpfs file, which stayed locked as in use until the VMM
  exited. Both completed the Nix handshake with a host listener over plain
  `--vsock`; the listener kept serving after the VMM was killed and exited
  cleanly on SIGTERM. Unmounting the store logged no short reply.
- The example guest booted with the README's commands. Three guests used one
  metadata listener on vsock port 5000 and whole-store file endpoints; each
  listed its 498-path closure through Nix, and one read and queried a store path
  from outside it. A second launch with a CID in use stopped at the `flock`. In
  an earlier run without the lock, the second VM booted and its vsock device
  failed to activate.
- The `isolated` example guest booted without a vsock device or metadata
  listener. It listed its 496-path closure from its bundled database, could not
  see or query a path outside its closure, added a private store path, and still
  had it after two restarts.
- With `--dax-cache-max-bytes` set to 64 MiB, two example guests booted without
  I/O errors and mapped the same 699 files, 109 MiB, which the cache kept by
  name beyond its cap. Before that change, two benchmark guests under a 16 MiB
  cap mapped no file in common. The files stayed after both guests exited, and
  the next worker to start left 59 MiB.
- With a 64 MiB DAX window and cache cap, a guest hashed 8,000 files three
  times, once four at a time. The passes agreed, without kernel or endpoint
  errors, over more than 180 cache generations.
- Three idle guests with KSM on merged 15,876 of 15,900 KiB of sealed kernel
  text each, in both arrangements. The host scanner was enabled for that test
  and restored afterward.
- The [benchmark](../bench/README.md) ran 1, 4 and 32 guests of the `shared` and
  `stock` families, and 32 of the other two. Each sealed guest merged its kernel
  text. A `stock` guest held 4 MiB less than with block integrity in its kernel.
- A booted benchmark guest emptied its initramfs: unevictable memory fell from
  72 MiB to none.
- The crosvm package build runs the `vm_memory` and `crosvm` unit tests.
- ARM64 guest configuration and boot artifacts evaluate, its kernel
  configuration generates, and every object the guest kernel patches touch
  cross-compiles for it. Native ARM64 KVM, sealing, DAX and isolation remain
  unvalidated.
- The E2E runner passes strict mypy and Ruff checks. Passing runs are silent;
  injected command failures, timeouts and readiness failures produce JSON
  diagnostics on stderr.

The x86 runs used these Nix outputs:

```text
2ir342cqnqnll8wadl49x45r513ziqqb-crosvm-super-0-unstable-2026-11-25
a7l9zx7533xpvycaypmpq1fy29axmrd4-supervm-snix
jii2ff7ymk2aalc4xbsmm9mpxf89m7gf-supervm-seal-fixture
```

The example, isolation, KSM and small-window runs of 2026-11-29 used earlier
Snix builds and a guest kernel with block integrity. Those builds differ in DAX
cache publication, directory inode allocation and the `FUSE_DESTROY` reply.

## Reproduce

On native Linux with Nix, Python 3.12 or later and device permissions:

```sh
python3 tests/kvm-preflight.py
python3 tests/e2e.py components
nix flake check ./example

fixture=$(nix build --no-link --print-out-paths --impure --expr '
  (builtins.getFlake ("path:" + toString ./.)).lib.supervm.sealFixtureFor builtins.currentSystem')
vmm=$(nix build --no-link --print-out-paths .#vmm)
snix=$(nix build --no-link --print-out-paths .#snix)
nix shell --inputs-from path:. nixpkgs#python3 nixpkgs#cpio --command \
  python3 tests/e2e.py guest --dax "$vmm/bin/crosvm" "$snix/bin/snix" \
  "$fixture" ./guest-evidence
```

The combined guest fixture currently targets x86_64. Omit `--dax` and choose a
new evidence directory to test ordinary reads. The
[seal fixture](guest-seal.md#run-the-shared-fixture) separately checks sealing
and KSM. It needs an already-enabled host scanner for KSM; hosts without
anonymous VMA names use `SUPERVM_SEAL_VMAS=unnamed-dontfork`.

The flake check builds and inspects the example; it does not boot it. The
example boots above were run by hand from the README, not by the suite.
Concurrent VM churn, worker isolation and heterogeneous-workload performance
still need validation. Only 4 KiB host/guest pages are configured; other
page-size combinations are not validated. See the
[test guide](../tests/README.md) for tooling and diagnostics.
