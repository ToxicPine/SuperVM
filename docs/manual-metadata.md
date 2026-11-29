# Manual Snix metadata handoff

The guest reads store files over virtio-fs and queries metadata over the
Nix daemon protocol. Give both Snix endpoints the same closure root.

The metadata command listens on a private host Unix socket. crosvm
reserves its CID in the kernel and attaches using that socket. Snix keeps
a duplicate of the reservation while its metadata listener and client
connections exist. crosvm adds the listener's port to the guest kernel
command line and boots the reusable base initrd. The guest relay connects
over vsock, where Snix checks the kernel-reported peer CID and enforces
the configured closure.

Run the two commands as the same host user. Choose a CID for the VM.
Trying to attach a CID that the kernel has already allocated fails before
the VM starts. A VMM exit closes its attachment. Snix closes the guest
listener and drains its client tasks before releasing the reservation.

## Attach the default x86_64 guest

This is an experimental single-guest recipe for a trusted 4 KiB-page x86_64
Linux KVM host. Build the matching no-DAX bundle before starting:

```sh
nix build --impure --out-link boot-artifacts --expr '
  let f = builtins.getFlake ("path:" + toString ./.);
  in f.lib.supervm.mkBootArtifacts {
    configuration = f.lib.supervm.exampleGuestFor builtins.currentSystem;
    daxMode = "never";
  }'
bundle=$(readlink -f boot-artifacts)
```

Do not substitute the ordinary bundle: it defaults to inode DAX. Use
matching crosvm and Snix packages from the same checkout. The x86 private-memory path requires
`--disable-sandbox`; do not use it for mutually untrusted workloads.

Before starting the listeners, set all four service URLs
(`BLOB_STORE_ADDR`, `CHUNK_STORE_ADDR`, `DIRECTORY_SERVICE_ADDR`,
`PATH_INFO_SERVICE_ADDR`) to the authorized host storage service endpoints.
Use explicitly configured persistent storage. In a private runtime
directory, point both endpoints at the built guest system:

```sh
umask 077
work=$(mktemp -d)
root=$(readlink -f "$bundle/system")
```

Upload the realized closure
with `nix path-info --json --json-format 1 --recursive "$root" |
snix store upload reference-graph -` before bringing up the guest-facing
listeners. The example assumes the default guest and no additional shares,
volumes, or network devices.

Start the metadata and filesystem listeners. The bundle supplies the
virtio-fs tag in `boot.json`.

```sh
snix nix-daemon --vm-socket "$work/metadata.sock" --closure-root "$root" &
metadata_pid=$!
tag=$(jq -er '.virtiofsTag' "$bundle/boot.json")
snix store virtiofs --closure-root "$root" --tag "$tag" \
  --ready-file "$work/fs.ready" "$work/fs.sock" &
fs_pid=$!
```

Wait for the metadata socket and for the filesystem worker to publish
`fs.ready`. Check that both processes are still running.
Set `state_image` to an absolute path to a private, writable ext4 image
used by no other VM. To make a disposable image inside the new private
directory, run `truncate -s 4G "$work/state.img"` followed by
`mkfs.ext4 "$work/state.img"`; never format an existing state image.

Set `cid` to the chosen CID and run crosvm in the foreground.

```sh
crosvm run -m 1024 -c 2 --serial type=stdout,console=true,stdin=true \
  -p "$(cat "$bundle/cmdline")" -s "$work/crosvm.sock" \
  --block "$state_image,ro=false,o_direct=false" \
  --vhost-user "type=fs,socket=$work/fs.sock" --vsock "$cid" \
  --snix-metadata-socket "$work/metadata.sock" \
  --disable-sandbox --private-ram-seal \
  --initrd "$bundle/base-initrd" "$bundle/kernel"
```

This selects seal-only mode and ordinary virtio-fs reads. When crosvm
returns, Snix tears down metadata automatically. Stop the filesystem
worker and wait for both listener processes before removing the private
runtime directory.

Before running the recipe on Linux, run `bash tests/native-boot-bundle.sh`
to build the no-DAX bundle and check its realized kernel, initrd, state-volume requirements, and kernel command line. This gate takes
no KVM access and does not exercise actual device attachment or sealing.


## DAX and ARM64 development

The same `vmm` and `snix` packages are available on both Linux architectures.
Use the same launch command with the ARM64 bundle and a matching state
volume. Its kernel reports core text through the same sealing protocol.
Native ARM64 validation remains open.

For `dax=inode` or explicit `dax=always`, use the matching guest bundle,
provide a private DAX cache root with `--dax-backing-dir`, and configure the
worker's `--dax-window-size`. For `always`, also pass `--dax-allow-unmarked`.
Pass `--require-fs-shmem "$work/fs.sock"` to crosvm so boot refuses an
incompatible backend instead of silently proceeding without a window.
Use a 4 KiB-page host for this profile. The `never` profile omits the DAX
cache and the SHMEM requirement. Native ARM64 DAX validation is outstanding.
