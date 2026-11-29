# SuperVM

> [!WARNING]
> Experimental. The rebased stack has not passed native KVM release gates.
> ARM64 is an opt-in development path with sealing and DAX disabled.

SuperVM is a memory-optimized runner for heterogeneous NixOS guests.
It shares authorized package data through Snix and gives each guest its own
writable upper store and state image.

```console
nix run .#supervm -- prepare ./my-vm
nix run .#supervm -- launch ./my-vm
```

## What is shared

On the x86_64 path, crosvm excludes the selected boot-kernel text
ranges from KSM until the guest requests sealing and the VMM makes them
read-only. SuperVM does not mark arbitrary guest RAM mergeable. Successful
deduplication still depends on host KSM and matching page contents.

In the default `dax=inode` mode, in-NAR `nix-support/fsmeta` declarations
select files eligible for DAX. Authorized mappings of the same blob can
reuse the same host backing file. Unmarked files can still be read normally;
`dax=always` explicitly bypasses the per-file eligibility check. Neither a
DAX marker nor read-only protection proves that sharing a page is safe
against timing or cache side channels. The x86_64 prototype also disables
crosvm sandboxing for its private boot memory path; do not deploy it as a
production boundary for mutually untrusted guests.

## Run it

Use an x86_64 Linux host with Nix flakes and KVM to exercise the experimental
sealed-boot profile. See the [integration status](docs/milestone-1-status.md)
for verification and the opt-in ARM64 procedure.

Preparation builds the guest and adds its packages to the shared store.
Launching boots that prepared guest with the state folder as its private layer.

Prepare first:

```console
nix run .#supervm -- prepare ./vm-a
nix run .#supervm -- prepare ./vm-b
```

Then, start the VMs in two terminals:

```console
nix run .#supervm -- launch ./vm-a
nix run .#supervm -- launch ./vm-b
```

The optional `--profile` flag selects a NixOS configuration:

```console
nix run .#supervm -- prepare --profile ./machines#web ./vm-web
nix run .#supervm -- launch ./vm-web
```

`launch` boots the last successfully prepared runner without evaluating the
guest again.

A guest profile can also set deployment sizing before preparation:

```nix
{
  microvm.mem = 1024; # MiB of guest RAM
  microvm.vcpu = 2;
  supervm.stateVolumeMiB = 8192; # initial capacity of state.img
}
```

The private state volume defaults to 4096 MiB. Re-preparing changes the
runner but does not resize an existing image. Use a fresh state directory
to test a new capacity without modifying the existing VM's data.

For networking, attach a pre-created Linux TAP device by name:

```nix
microvm.interfaces = [{
  type = "tap";
  id = "svm-web";
  mac = "02:00:00:00:00:01";
}];
```

Create the TAP on the host for the account running SuperVM, attach it to
an existing bridge, and bring it up before launch. SuperVM does not create
the bridge or configure addressing. Use a distinct TAP and MAC per guest
and configure guest addressing in the profile. Test on an isolated bridge
before exposing the guest to another network.

`launch --dax-window=BYTES` sets the DAX window size (default 1 GiB). It
costs the guest 16 MiB of RAM per GiB, so size it to the files a guest maps at
once, not to the store:

```console
nix run .#supervm -- launch --dax-window=536870912 ./vm-a
```

Select `--dax=never`, `--dax=inode` (the default), or `--dax=always` while
preparing:

```console
nix run .#supervm -- prepare --dax=always ./vm-a
nix run .#supervm -- launch ./vm-a
```

### Run the shared Snix store as a NixOS user service

Import `nixosModules.host` and set `services.supervm.managedStore = true`.
After stopping any existing local SuperVM launches, start the service as
the same user who runs SuperVM:

```console
systemctl --user start supervm-store.service
export SUPERVM_STORE_MODE=managed
supervm prepare ./my-vm
supervm launch ./my-vm
```

The service owns the default `~/.local/state/supervm-v2` store and exposes
its administrative socket only to that user. Managed mode does not fall
back to starting a local daemon; don't mix both modes against the same
database. It changes shared store process ownership only: per-VM metadata
and filesystem workers still launch with the VM, and local gRPC is still
used. Native systemd and KVM runtime validation is pending.

To run an already prepared guest in its own user-service cgroup, add
`services.supervm.guests.web.stateDirectory = "/absolute/path/to/my-vm";`
to the host configuration. Then run
`systemctl --user start supervm-guest-web.service`. The unit starts the
store dependency and stops if that dependency goes away. It never prepares
or rebuilds the guest. Use `journalctl --user -u supervm-guest-web.service`
for console output; the unit does not provide an interactive console.

Guest user units enable memory, CPU, I/O, and task accounting. Limits are
optional and unset by default. For example:

```nix
services.supervm.guests.web = {
  stateDirectory = "/absolute/path/to/my-vm";
  memoryMaxMiB = 1536;
  cpuQuotaPercent = 175;
  tasksMax = 128;
};
```

These limits apply to the whole guest unit, including crosvm and its per-VM
Snix workers, not to guest RAM alone. The managed shared store is a different
unit. Inspect both with `systemctl --user show UNIT -p ControlGroup -p MemoryCurrent -p CPUUsageNSec -p TasksCurrent`.
Cgroup memory numbers report charges, not a fair division of shared pages:
a shared cache page can be charged to one unit while other guests use it.
Do not sum per-process RSS or treat a guest's cgroup charge as its private
memory; measure the whole deployment separately. Test limits on the target
host before enabling them, especially when starting several guests together.

### Build boot artifacts without a launcher

On x86_64 Linux, build the default guest bundle with
`nix build .#guest-boot-artifacts --out-link boot-artifacts`. This builds
boot inputs only; it does not prepare a state image or start any services.


`lib.supervm.mkBootArtifacts { profile = { flakeRef = "..."; attribute = "..."; }; }`
builds a guest bundle with `system`, `kernel`, `base-initrd`, `cmdline`, and a versioned
`boot.json` descriptor. Drop `profile` for the default guest. On x86_64 the
bundle includes `ranges.json` from the same derivation as the direct-boot
kernel. ARM64 requires `system = "aarch64-linux"; daxMode = "never";`.

Pass the command line as one argument to crosvm: `-p "$(cat "$bundle/cmdline")"`.

`boot.json` lists the guest volumes in attachment order, with filesystem,
initial size, mount point, and block device options. It deliberately does
not include host image filenames. The default guest expects one writable
ext4 state volume; use an existing matching volume or format a new image,
never an existing image with data.

The bundle does not start a VM or provision storage. Use its `system` as
the Snix closure root. A direct VMM invocation still needs a private state
volume, virtio-fs and metadata endpoints, and a per-launch metadata credential
appended to the base initrd. The bundle makes NixOS build outputs independent
of those runtime inputs; the wrapper-free boot flow is not validated yet.
See the [manual metadata handoff](docs/manual-metadata.md) for the listener
and private initrd steps.


On x86_64 Linux, `nix run .#vmm -- --help` and
`nix run .#snix -- --help` invoke the packaged crosvm and Snix binaries
directly, without the prototype launcher. The Snix package installs one
executable: `snix store` handles storage preparation and virtio-fs, and
`snix nix-daemon` serves guest metadata. They are subcommands of the same
binary, not wrapper-dispatched programs. Snix can run independently of a
VM; crosvm takes explicit boot inputs and device endpoints. These entry
points do not yet automate registration, state volume setup, or metadata
credentials.

To smoke-test Snix preparation without crosvm, put the patched `snix` and
`nix` on PATH and run
`bash tests/direct-sandbox-store.sh "$(readlink -f ./boot-artifacts/system)"`
on Linux. The test ingests the realized closure via Nix's native path-info
JSON, builds an index, and starts a closure-scoped virtio-fs socket using
Snix's direct local services. It does not start a gRPC daemon or a VM.
Local database operations are sequential in this test; it does not
exercise concurrent ingestion, DAX, or a frontend connection.

For a manual import from a signed cache, pass a Nix public key with
`snix store upload --require-signature-key "$public_key" reference-graph manifest.json`.
The manifest must include a trusted signature for every entry. Repeat the flag
for key rotation; each entry must verify against at least one supplied key.
This command reads the realized paths from the local Nix store; it does not
fetch NARs from the cache. Without the flag, it verifies newly ingested NAR
bytes against the supplied metadata but does not authenticate the manifest.
The prototype launcher does not currently set a signature policy.
