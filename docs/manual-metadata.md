# Manual Snix metadata handoff

The guest reads store files over virtio-fs and queries store metadata over
the Nix daemon protocol. The host initrd tool and guest relay connect that protocol
to the host's scoped Snix listener.

1. At launch, `private-initrd.py` copies the reusable base initrd and appends
   the listener port and the VM's 32-byte token. crosvm boots this private
   copy.
2. During boot, an initrd systemd unit moves the credential into
   `/run/supervm-private/metadata` with mode `0400` and removes the initrd
   copy before switching root.
3. In the running guest, the lower store URL points to a Unix socket.
   systemd starts `metadata-relay.py` for each connection. The relay
   connects to the host over vsock, sends the token, and copies Nix
   protocol traffic in both directions. Snix checks the peer CID and
   token and serves the authorized closure.

This procedure requires Linux vsock, the patched Snix CLI, and a realized
guest boot bundle. Ingest the bundle's system closure before starting
the listener. Use the same closure root for virtio-fs and metadata.
Point both workers at the same host storage services when they share
the store.

Before starting the metadata listener, ensure the host's `vhost_vsock`
transport is loaded. A device node alone is not evidence that the module is
active: binding to host CID 2 can fail with `EADDRNOTAVAIL` until
`vhost_vsock` loads. On NixOS set `boot.kernelModules = [ "vhost_vsock" ];`
on the host, or open `/dev/vhost-vsock` first on kernels where that autoloads it.

Choose a CID through your host's VM CID allocator. Keep that allocation
until both the VM and the associated listeners have stopped. A CID alone
does not authorize requests, and these commands do not allocate one.

In a host shell, set `bundle` to the realized boot bundle and `cid` to the
allocated CID. Keep the following directory private and use a fresh one on
every launch:

```sh
umask 077
work=$(mktemp -d)
root=$(readlink -f "$bundle/system")
head -c 32 /dev/urandom >"$work/token"
snix nix-daemon -l vsock:2:4294967295 \
  --closure-root "$root" --peer-cid "$cid" \
  --metadata-token-file "$work/token" --ready-file "$work/port" &
metadata_pid=$!
```

Check that the listener is still running and that its new readiness file
contains a complete port line before continuing. If it fails to become
ready, stop it and do not boot. From the SuperVM source checkout:

```sh
IFS= read -r port <"$work/port"
python3 nix/tooling/private-initrd.py \
  "$bundle/base-initrd" "$work/initrd" "$work/token" "$port"
rm -- "$work/token"
```

Give this private initrd to crosvm via `--initrd "$work/initrd"` and use
the same CID for its vsock device. The initrd contains a bearer credential:
do not copy it into the Nix store or publish it. Stop the VMM before
stopping its listeners in normal teardown; wait for them to exit before
removing the private files and returning the CID. If the listener dies
during execution, the old token and readiness file are not valid for a
new deployment. Start a fresh instance instead.

The initrd archive format and exclusive output creation are covered by
`bash tests/private-initrd.sh`. The handoff also passed the
[native x86_64 guest test](native-x86-validation.md).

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

Before starting the metadata listener above, set all four service URLs
(`BLOB_STORE_ADDR`, `CHUNK_STORE_ADDR`, `DIRECTORY_SERVICE_ADDR`,
`PATH_INFO_SERVICE_ADDR`) to the authorized host storage service endpoints.
Use explicitly configured persistent storage. Upload the realized closure
with `nix path-info --json --json-format 1 --recursive "$root" |
snix store upload reference-graph -` before bringing up the guest-facing
listeners. The example assumes the default guest and no additional shares,
volumes, or network devices.

In the same private directory as the metadata handoff, start the filesystem
listener. Obtain `tag` from `boot.json` (`virtiofsTag`):

```sh
tag=$(jq -er '.virtiofsTag' "$bundle/boot.json")
snix store virtiofs --closure-root "$root" --tag "$tag" \
  --ready-file "$work/fs.ready" "$work/fs.sock" &
fs_pid=$!
```

Check that the worker is still alive, its socket exists, and the new
readiness file says `ready`. Do not proceed if either listener exits.
Set `state_image` to an absolute path to a private, writable ext4 image
used by no other VM. To make a disposable image inside the new private
directory, run `truncate -s 4G "$work/state.img"` followed by
`mkfs.ext4 "$work/state.img"`; never format an existing state image.

With the private initrd already assembled, invoke crosvm in the foreground:

```sh
crosvm run -m 1024 -c 2 --serial type=stdout,console=true,stdin=true \
  -p "$(cat "$bundle/cmdline")" -s "$work/crosvm.sock" \
  --block "$state_image,ro=false,o_direct=false" \
  --vhost-user "type=fs,socket=$work/fs.sock" --vsock "$cid" \
  --disable-sandbox --private-ram-seal \
  --initrd "$work/initrd" "$bundle/kernel"
```

This selects sealing without KSM and requests no DAX window. It is not
a parity test for either sharing mechanism. If crosvm returns, stop both
listeners and wait for both before cleaning up or releasing the CID.
The direct no-DAX guest has booted on the IdeaPad with these attachments;
see the [native evidence](native-x86-validation.md) for the scoped
metadata and upper-store persistence checks.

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
