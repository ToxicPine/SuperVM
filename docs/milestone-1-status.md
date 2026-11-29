# Rebased baseline status

> Historical notes below describe increments of the rebase, including the
> now-removed shell launcher. Use the [README](../README.md) and
> [manual setup](manual-metadata.md) for current commands.


The root lock records crosvm `4cfcb4055c6227cfbe57d7002858de58524ba02f`
and Snix `1ec7a4a4666342e07b7eb9eaf90fa9913ec8fd92`. This is a candidate pair.

- Crosvm uses seven rebased patches and a startup DAX negotiation check. SuperVM's external virtio-fs path uses
  the generic vhost-user frontend. The old built-in passthrough patch was
  removed, and built-in virtio-fs is rejected when private boot RAM is selected.
- Snix uses BlobEngine for DAX materialization and normal file reads.
  The upstream directory-stream drain replaces the local fix. The lock and
  generated Cargo.nix pin vhost 0.16.0 and vhost-user-backend 0.22.0.
  Dependency patches align SHMEM with bit 22 and advertise FUSE 7.36.
- Preparation ingests Nix path-info JSON directly. It writes new shared
  storage and preparation records under `supervm-v2`. Run `supervm prepare`
  again for each guest. The caller's upper-store directory still owns
  `state.img`.
- The runner records its effective DAX mode. With `never`, the launcher
  starts Snix without a DAX backing directory or window and rejects an
  explicit `--dax-window`.

## Verification

The crosvm series applied on its pinned source, and its package derivation
evaluated for both Linux architectures. The packaged Snix source series
applied on Darwin. The Darwin CLI accepted a native path-info JSON document
over stdin and uploaded a one-file closure to a Unix-socket Snix daemon
using separate blob and chunk stores. Linux-only virtio-fs and index paths
were excluded from that smoke test.

The root Linux Snix evaluation schedules source patching on Linux. For
inspection from macOS, apply the same source patches locally and import the
result with each Linux system. Both Linux CLI derivations evaluated this way.
Their recursive build graphs included the FUSE 7.36 patch on
fuse-backend-rs 0.14.0 and the SHMEM bit correction on vhost 0.16.0.

```sh
src=$(nix build --impure --no-link --print-out-paths --expr '
  let f = builtins.getFlake ("path:" + toString ./snix);
  in f.inputs.nixpkgs.legacyPackages.${builtins.currentSystem}.applyPatches {
    name = "snix-source-patched";
    src = f.inputs.snix-src;
    inherit (f.lib) patches;
  }')
for system in x86_64-linux aarch64-linux; do
  drv=$(SNIX_PATCHED_SRC="$src" SNIX_TARGET="$system" nix eval --impure --raw --expr '
    let f = builtins.getFlake ("path:" + toString ./snix);
        system = builtins.getEnv "SNIX_TARGET";
        depot = import (builtins.toPath (builtins.getEnv "SNIX_PATCHED_SRC")) {
          localSystem = system;
        };
    in (f.lib.snixCliFor depot).drvPath')
  nix derivation show --recursive "$drv" |
    jq -r '.derivations[].env.patches // empty' |
    sort -u |
    grep -E 'FUSE-protocol-7\.36|SHMEM-protocol-feature-bit-to-22'
done
```

The runner build script evaluated and included the selected DAX mode. A
shell fixture checked all three prepared modes and verified rejection of
a window in `never` mode.

```sh
nix eval path:.#packages.x86_64-linux.snix.drvPath
nix eval path:./vmm#packages.aarch64-linux.crosvm-super.drvPath
bash -n super/cli/launch.sh
git diff --check HEAD
```

The next integration check is a native x86_64 boot with the locked pair,
including SHMEM negotiation and mapping in `inode` and `always`, and ordinary
reads in `never`. The launcher requires SHMEM, BACKEND_REQ, REPLY_ACK and a nonzero window
for DAX-enabled guests. The incompatible-peer rejection path still needs
a Linux integration test.
The seal, KSM accounting, reclaim and repeated teardown checks remain open
on x86_64. Native ARM64 testing remains open.

## ARM64 development boot path

The ARM64 development runner uses a kernel with the virtio and overlay
root drivers built in. It does not apply the x86 seal patch or the DAX
patches, and it requires explicit `dax=never`. The launcher reports that
reduced-sharing mode before boot. The root flake's release packages and
apps remain x86_64-only.

On an ARM64 Linux development host, build and try the opt-in launcher:

```sh
nix build --impure --out-link result-arm64 --expr '
  (builtins.getFlake ("path:" + toString ./.)).lib.supervm.arm64DevelopmentLauncher'
./result-arm64/bin/supervm prepare --dax=never ./state-arm64
./result-arm64/bin/supervm launch ./state-arm64
```

`bash tests/runner-eval.sh` checks both runner evaluations, failure for
ARM64 `inode` and `always`, and the absence of an ARM64 release package.
It does not build the kernel or verify native boot, FDT/console behavior,
vsock, page-size compatibility, or isolation. The first native run should
record the host and guest page sizes, mount the ordinary-read lower store,
and verify CID/token-scoped metadata access before enabling any sharing.

On the native host, record `uname -a`, `getconf PAGESIZE`, and the
launch console from a fresh preparation. In the guest console run
`tests/native-guest-smoke.sh` (copy the file in or paste its contents into
Bash). This checks the default virtio-fs mount, the private credential
handoff, and a real Nix metadata query through the authenticated guest
relay. Run it as root. The script does not infer DAX mapping, KSM sharing,
or a successful seal from a passing metadata query; verify those
separately. This check has not run on a native guest yet.

The x86_64 sealed-boot range producer uses 4 KiB guest page units.
The launcher rejects non-4-KiB host pages for this profile before
starting VM services. This is a conservative launch prerequisite, not
a native validation result. ARM64 ordinary-read development launches
report the host page size without claiming any validated host/guest
page-size pair. `bash tests/boot-profile.sh` exercises both policy gates.

## Castore filesystem regression check

```sh
nix build --no-link path:./snix#checks.aarch64-darwin.castore-fs
```

The flake check includes the pinned CA bundle as `SSL_CERT_FILE` in
`testPreRun`, matching the upstream castore package. Without it, two HTTPS
channel construction tests failed before exercising the cache. The cache
requires an exact castore file size at its API boundary, rejects cached
entries of another size, and refuses a blob stream that would write past the
expected size. A regression test checks that an overlong stream publishes
neither a cache entry nor a remaining staging file. This is a per-blob bound,
not a disk quota or a reclamation policy.

The Linux check enables `virtiofs` and applies the same dependency ABI
patches as the CLI. The Darwin check does not exercise Linux FUSE, SHMEM
negotiation, or live DAX mappings.

Verified on November 28, 2026: **356 passed, 1 ignored** on Apple Silicon,
including the overlong stream regression. Both Linux castore check
derivations evaluated using the locally patched source procedure above
(substitute `(f.lib.checksFor depot f.inputs.nixpkgs.legacyPackages.${system}).castore-fs.drvPath`
for the CLI derivation expression). Both build graphs contain the FUSE
and SHMEM dependency patches. Neither Linux check was built or run here.

### Host seal evidence on x86_64

With two identical guests running, save each VMM's seal log and, after KSM
has had time to scan, run `awk -f tests/sealed-smaps.awk /proc/PID/smaps`
against each crosvm process (use the actual crosvm PID, not the launcher).
The check requires read-only and mergeable labeled boot VMAs and nonzero
per-VMA KSM accounting. It needs a kernel that exposes VMA names and the
`KSM:` field. Record the two snapshots and the kernel version. To attribute
sharing to these guests, use a controlled host with no other KSM workloads
and compare one-guest and two-guest runs. The check alone cannot identify
the sharing peer, verify KVM slot permissions, or prove device isolation.

`bash tests/sealed-smaps-test.sh` passed against synthetic snapshots, including
writable, unmerged, and ineligible failure cases. Native evidence is pending.

The launcher now rejects DAX window sizes outside its signed 64-bit
arithmetic range before checking 2 MiB alignment. This prevents a decimal
value that wraps to an aligned value in Bash from passing launch preflight.
`bash tests/arguments.sh` covers that failure. Passing the parser is not a
claim that the requested aperture fits the VMM's address space.

Prepared guests now recover missing runtime coverage markers on launch
(e.g. after tmpfs is cleared by a reboot). The launcher uses the same
idempotent closure ingestion path as preparation, publishes coverage only
after a successful upload, then leases an index generation. A shell fixture
(`bash tests/closure-ingestion.sh`) verified missing-marker recovery, failed
upload handling, and reuse of existing coverage. Native reboot testing is
still pending.

Shutdown signals now use Linux pidfds. The launcher still records process
start times, but checks the record after opening a pidfd and sends TERM
(and, after a timeout, KILL) to that descriptor, not the numeric PID.
Per-VM teardown no longer depends on matching a command-line substring.
An unsuccessful shutdown preserves the affected service socket and reports
failure. This is a launcher safety improvement, not a replacement for the
versioned registration contract or cgroup-based supervision. Run
`python3 tests/stop-process.py` on Linux; this test skipped on macOS.

The guest template now exposes `supervm.stateVolumeMiB` for newly created
private state images (default unchanged at 4096 MiB). The pinned microvm.nix
volume script creates and formats the image only when absent; existing
images are not resized. The README documents this alongside the existing
RAM and vCPU profile options. Both runner evaluations passed
(`bash tests/runner-eval.sh`); actual image creation remains a Linux test.

`bash tests/profile-eval.sh` now verifies that profile RAM, vCPU count,
state volume sizing and TAP attachment make it into the generated crosvm
launcher. This is command generation evidence, not a live network test.

Launch checks `KVM_GET_API_VERSION` as the current account before starting
Snix services or recovering closure coverage. A missing or inaccessible KVM
device fails early. `bash tests/kvm-preflight.sh` verified that a failed probe
does not start services. The real probe reported missing `/dev/kvm` on macOS;
a successful probe would establish API access, not feature parity or a boot.

`supervm stats STATE_DIR` queries crosvm balloon statistics, and
`supervm shutdown STATE_DIR` sends a virtual power-button event. They use
the pinned crosvm CLI directly and bypass initialization and storage locks.
A successful shutdown request does not mean the guest has finished shutting
down. The socket dispatch test passed; live crosvm replies remain untested.

Per-VM workers no longer inherit the service/publication lock descriptor.
Only the launcher and VMM retain the CID descriptor; the filesystem worker
retains its index generation and upper-state locks. The shell descriptor
regression test (`bash tests/worker-locks.sh`) passed. This reduces cross-
component authority but is not worker sandboxing or a host-wide allocator.

Snix patch 0036 bounds the operator reference-graph import command to
64 MiB of JSON and 1–64 uploads in flight (default 10). Oversized
input is rejected rather than truncated. These are per-invocation
limits on the manifest and work concurrency, not limits on total
ingested content, JSONL mode, or storage growth.

The patch 0036 snapshot built and passed 10 Snix CLI store tests on
aarch64-darwin, including the exact-size/oversize regression. Reproduce
the CLI test build (substitute the desired host system) with:

```sh
nix build --no-link --impure --expr '
  ((builtins.getFlake ("path:" + toString ./snix)).lib.depotFor "aarch64-darwin")
    .snix.crates.workspaceMembers.snix-cli-store.build.override { runTests = true; }
'
```

Patch 0037 also rejects repeated parsed store digests before constructing
the ingestion DAG, since PathInfo storage is keyed by digest, not by full
path. The 0037 aarch64-darwin snapshot passed all 11 CLI store tests,
including the same-digest alias regression. Linux virtio-fs remains open.

### Snix ingestion verification (November 28, 2026)

Patches 0038–0044 reject inconsistent cached path metadata, preflight
reference graphs for missing entries and cycles, and verify a freshly
ingested path's rendered NAR size and SHA-256 before publishing its
PathInfo. Operators can also require a valid Nix signature by supplying
one or more `--require-signature-key` flags. A PathInfo hit does not bypass
signature verification. A repeat import checks declared metadata against
existing PathInfo; it is not a rehash or repair of existing backing content.
Failed uploads can leave unreferenced content for future reclamation.

The aarch64-darwin Snix CLI test build with patch 0044 passed 13 tests and
1 additional test target. The following integration tests also passed with
the built CLI and Determinate Nix 3.23.2 (Nix 2.35.3):

```sh
SNIX_STORE=/path/to/built/bin/snix-store bash tests/upload-nar-verification.sh
SNIX_STORE=/path/to/built/bin/snix-store bash tests/upload-signature-policy.sh
```

The second test generates disposable keys and signs a local file-cache copy
using Nix, without modifying the host's store signatures. It verifies that a
signed manifest works on initial and repeat import, and that unsigned input,
a same-name wrong key, and signed-but-altered metadata are rejected. This
covers the CLI and local storage composition, not the Linux VMM path.

The native guest smoke test accepts an optional expected mount option
(e.g. `sudo bash tests/native-guest-smoke.sh inode`). It fails if the
option is absent or differs. Run without an argument to capture mount
options on kernels that omit the default. A mount option is not evidence
of SHMEM negotiation or successful DAX mappings; those require separate
host-side checks. The test also repeats the authorized Nix query after
the alias denial to detect a listener that stopped serving requests.

Run `bash tests/native-components.sh` on each Linux architecture before
the KVM gate. It builds the two packages, checks the crosvm-to-Snix hello,
exercises NAR and signature checks, and starts a scoped virtio-fs backend
with local storage. This does not attach a virtio-fs frontend, boot a VM,
or test KSM. The script's syntax and non-Linux rejection were checked;
neither Linux run has been performed here.

### Offline DAX backing-cache maintenance

Snix patch 0064 adds a dry-run inventory and explicit offline prune:

```sh
nix run .#snix -- store dax-cache-prune /path/to/dax-cache
# After stopping all VMMs and workers that use this directory and preventing restart:
nix run .#snix -- store dax-cache-prune /path/to/dax-cache --all-vms-stopped
```

The prototype launcher uses `${XDG_STATE_HOME:-$HOME/.local/state}/supervm-v2/dax-backing`.

Use only a dedicated, operator-owned DAX backing directory. Participating
workers hold a shared cache lease for their lifetime; maintenance takes an
exclusive lease or refuses to proceed. The lease does not cover older workers
or detect a VMM that retained a descriptor or mapping after its worker exited.
`--all-vms-stopped` is an operator assertion, not a VMM liveness check. Keep
launches stopped until maintenance returns. The command removes only regular,
canonical digest-named files and, since patch 0066, regular files at the
sixteen known staging paths. It leaves locks, indexes, and authoritative
Snix objects in place. It is safe to rerun after an interrupted prune.

Published and staging logical bytes are reported separately. They can refer
to the same inode if a worker crashed after hard-linking a published entry.
Neither number measures disk blocks freed or memory held by a mapping.
This is an offline reset, not online
GC, a disk-growth budget, or protection against stale or mixed-version workers.

The aarch64-darwin FUSE-enabled castore suite passed 379 tests (one ignored),
including shared lease lifetime across clones, exclusive maintenance, dry-run,
and filtering of unrelated files. The CLI smoke test is independently runnable
as `SNIX_STORE=/path/to/snix-store bash tests/dax-cache-prune.sh` and is included
in the native Linux two-component gate.
The standalone CLI build passed 13 tests plus one additional test target, and
the smoke test passed against that binary on aarch64-darwin.


The native component gate also checks that an independently invoked maintenance
command is refused while a real scoped virtio-fs worker holds the cache lease,
and succeeds again after the worker exits. This covers process lifetime, not a
live guest mapping. Shell syntax was checked; the process test requires Linux.

To collect DAX backing evidence, keep the same authorized file extent mapped
in two guests, and capture each crosvm process's `/proc/PID/maps` into separate
snapshots. Run `python3 tests/dax-shared-backing.py CACHE_FILE OFFSET LENGTH VM1.maps VM2.maps`
while the backing file still exists. This checks that both snapshots map the
same device, inode, and file extent as shared read-only. The operator must
verify the snapshots came from distinct running VMs and the extent came from
the guest exercise. This does not prove residency, reclaim, or guest mount
policy. Synthetic checks passed via `bash tests/dax-shared-backing-test.sh`;
the native exercise remains unverified.

For the guest side of the shared-backing exercise, run
`python3 tests/dax-hold-extent.py /lower-store/store/PATH/FILE OFFSET LENGTH`
in each guest, using the same eligible file and a common page-aligned
extent. Wait for both READY lines before collecting host snapshots and
leave both commands running until the snapshots are saved. Press Enter to
release each guest mapping. The helper requests a shared read-only mapping
and faults each page, but a READY line alone does not imply DAX: buffered
virtio-fs can also fulfill the request. Require host backing evidence too.

Run the same host checker with `--absent` for a negative control: any overlap
with the identified backing inode fails, even a partial, private, or
writable mapping. Keep the known backing file in place for the comparison.
Use this for `dax=never` or after a confirmed DAX reclaim event; guest
`munmap` by itself need not immediately reclaim the virtio-fs window.

### Direct Snix executable (November 29, 2026)

Patch 0093 links the store and Nix-daemon command implementations into the
same `snix` executable on the existing Snix pin. Regenerating `Cargo.lock`
and `Cargo.nix` added one workspace dependency and no third-party version
changes. The SuperVM package no longer installs the upstream dispatcher or
its libexec programs. This changes executable packaging, not the service
model: independently invoked commands still own separate service instances.

On `aarch64-darwin`, the package installed exactly one Mach-O executable.
The store crate passed 15 tests and the separately tested Nix-daemon CLI
crate passed 19. The packaged executable passed live host-control and scoped
Nix-protocol tests, NAR and signature validation, deterministic offline
index generation, DAX policy inspection, and offline cache pruning:

```sh
out=$(nix build --no-link --print-out-paths --impure --expr '
  let f = builtins.getFlake ("path:" + toString ./snix);
  in f.lib.snixCliFor (f.lib.depotFor "aarch64-darwin")
    f.inputs.nixpkgs.legacyPackages.aarch64-darwin')
export PATH="$out/bin:$PATH"
python3 tests/control-probe.py "$out/bin/snix"
bash tests/scoped-store.sh "$out/bin/snix"
for test in upload-nar-verification upload-signature-policy offline-index \
  dax-policy dax-cache-prune; do
  bash "tests/$test.sh"
done
```

No Linux virtio-fs/vsock or KVM behavior was exercised by these tests. See
`tests/native-components.sh` for the Linux component gate. Host control is
still probe-only; it does not start or lease live endpoints.
