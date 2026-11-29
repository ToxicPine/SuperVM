# SuperVM

SuperVM runs NixOS guests using two independently runnable binaries:
a crosvm-based VMM and a Snix tool/daemon.

> [!WARNING]
> Experimental.

| Directory | Responsibility |
| --- | --- |
| [`vmm/`](vmm/) | crosvm build, virtual devices, guest memory, boot, and sealing |
| [`snix/`](snix/) | Snix build, closure ingestion, storage, virtio-fs, and Nix protocol service |
| [`guest/`](guest/) | Guest kernel configuration, patches, and guest-side Nix store integration |
| [`nix/`](nix/) | Host NixOS module and host tooling |
| [`example/`](example/) | Sample NixOS configuration and direct-boot image builder |
| [`tests/`](tests/) | Component, protocol, and native Linux/KVM validation |
| [`docs/`](docs/) | Design, verification evidence, and migration |

On x86_64 or ARM64 Linux with Nix flakes enabled:

```console
nix build .#vmm .#snix
nix run .#vmm -- --help
nix run .#snix -- --help
nix build .#guest-boot-artifacts --out-link boot-artifacts
```

`snix store` prepares storage and serves virtio-fs; `snix nix-daemon` serves
guest metadata. Both are subcommands of the same binary. Run the VMM with
explicit boot inputs and device endpoints. There is no `supervm prepare`
or `supervm launch` wrapper on this branch.

## What is shared

With `--private-ram-seal`, crosvm boots with ordinary RAM, freezes the
guest-reported ranges in private read-only mappings, and then activates
virtio devices. This mode leaves KSM disabled. The separate x86_64 KSM
mode can merge approved kernel text only after the seal. See the
[sealing contract](docs/guest-seal.md).

In the default `dax=inode` mode, in-NAR `nix-support/fsmeta` declarations
select files eligible for DAX. Authorized mappings of the same blob can
reuse the same host backing file. Unmarked files can still be read normally;
`dax=always` explicitly bypasses the per-file eligibility check. Neither a
DAX marker nor read-only protection proves that sharing a page is safe
against timing or cache side channels. The x86_64 prototype also disables
crosvm sandboxing for its private boot memory path; do not deploy it as a
production boundary for mutually untrusted guests.

## Build and boot a guest

On either Linux architecture, build the default `dax=inode` guest bundle with
`nix build .#guest-boot-artifacts --out-link boot-artifacts`. This builds
boot inputs only; it does not prepare a state image or start any services.


Pass your evaluated NixOS configuration to the builder.

```nix
supervm.lib.supervm.mkBootArtifacts {
  configuration = self.nixosConfigurations.myGuest;
}
```

The builder takes the architecture from the configuration. The bundle
contains `system`, `kernel`, `base-initrd`, `cmdline`, and a versioned
`boot.json` descriptor. The flake's example package uses
`lib.supervm.exampleGuestFor system`.
Choose `daxMode = "never"` in `mkBootArtifacts` for ordinary
reads, or `daxMode = "always"` to explicitly allow all eligible regular files.
Both DAX profiles specify 4 KiB host and guest pages, and a 64 KiB guest
allocation unit; these are configured requirements, not parity evidence.

Pass the command line as one argument to crosvm: `-p "$(cat "$bundle/cmdline")"`.

`boot.json` lists the guest volumes in attachment order, with filesystem,
initial size, mount point, and block device options. It deliberately does
not include host image filenames. The default guest expects one writable
ext4 state volume attached as the first block device (`/dev/vda`); use an existing matching volume or format a new image,
never an existing image with data.

After Nix builds the bundle, upload its realized system closure with
Snix's `store upload reference-graph` command.

```sh
root=$(readlink -f ./boot-artifacts/system)
nix path-info --json --json-format 1 --recursive "$root" |
  snix store upload reference-graph -
```

Start both Snix endpoints with that closure root. Give crosvm the
endpoint paths and a private state volume. crosvm attaches to the
metadata listener and passes its port to the guest. The direct no-DAX
x86_64 boot passed on the IdeaPad. The manual handoff includes the
listener and launch commands. [Manual metadata handoff](docs/manual-metadata.md)

For an optional private administrative store service or shared CID pool,
import `nixosModules.host` and enable `services.supervm.managedStore` or
`services.supervm.sharedCidPool` respectively. Start the administrative
store with `systemctl --user start supervm-store.service`. This does not
start a VMM or provision per-VM guest endpoints.

## Verify the components

Run `bash tests/native-components.sh` on native Linux. See the
[integration status](docs/milestone-1-status.md) for what has and has not
been verified.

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
