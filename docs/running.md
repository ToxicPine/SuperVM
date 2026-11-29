# Host setup and guest lifecycle

Use the [README](../README.md#run-it) for the build, import and launch commands.
The [example host module](../example/host/default.nix) installs the components,
configures KVM access and supplies the store and metadata services for one user.
Supply the operator's login credentials in your host configuration.

## Host services without the host module

In `nix develop`, start one store daemon with persistent local storage, and one
metadata listener for the guests:

```sh
umask 077
state="${XDG_STATE_HOME:-$HOME/.local/state}/supervm"
socket="$XDG_RUNTIME_DIR/supervm-store/store.sock"
mkdir -p "$state/blobs" "$state/chunks" "${socket%/*}"
snix store daemon -l "$socket" \
  --blob-store-addr "objectstore+file:$state/blobs" \
  --chunk-store-addr "objectstore+file:$state/chunks" \
  --directory-service-addr "redb:$state/directories.redb" \
  --path-info-service-addr "redb:$state/pathinfo.redb" &

export BLOB_STORE_ADDR="grpc+unix:$socket" CHUNK_STORE_ADDR="grpc+unix:$socket"
export DIRECTORY_SERVICE_ADDR="grpc+unix:$socket"
export PATH_INFO_SERVICE_ADDR="grpc+unix:$socket"
until [ -S "$socket" ]; do sleep 0.1; done
snix supervm metadata -l vsock:2:5000 --whole-store
```

Only one daemon may own these databases. Both services are independent of any
guest: start them once, and do not stop them while guests need them.

The metadata port belongs to the whole host, not to a user, so only one listener
can hold port 5000. To use another port, pass it to the listener and set
`supervm.metadataPort` in the guest configuration. Guests built with
`lowerStoreMetadata = "bundle"` use no listener.

## Launch, readiness and shutdown

Each guest has two processes, a file endpoint and crosvm. Start them inside one
`flock` on the guest's CID, as the README does:

```sh
(
  flock -n 9 || exit 1
  snix store virtiofs … --ready-file "$work/fs.ready" "$work/fs.sock" &
  until [ -e "$work/fs.ready" ]; do sleep 0.1; done
  crosvm run … --vsock "$cid" …
  wait
) 9>"$XDG_RUNTIME_DIR/supervm-cid-$cid.lock"
```

Both processes inherit descriptor 9. The lock is released when the last of them
exits, whatever order they stop in and even if the shell is killed, so no
cleanup step is needed. Where several users launch guests, lock
`/run/supervm-cids/$cid` from the host module instead, opened read-only with
`9<`.

The file endpoint writes `--ready-file` once its socket is listening. In a
script that should not wait forever, also check that the endpoint is still
running:

```sh
until [ -e "$work/fs.ready" ]; do
  kill -0 "$fs_pid" || exit 1
  sleep 0.1
done
```

When crosvm exits, the file endpoint loses its connection and exits too. Give
each running VM its own writable state image, work directory and CID. Never
format an existing state image. Keep it if the guest's changes should persist.

To update a guest, build its new bundle, import its closure, then stop the guest
before booting the new bundle with its state image. Back up that image before
changes; do not mix guest architectures in one writable store.

## Sharing modes and host requirements

The example uses `dax=always` and `--dax-allow-unmarked`. For selective sharing,
build with `daxMode = "inode"` and omit that worker flag. Both modes require
`--require-fs-shmem` on crosvm. For ordinary reads, build with
`daxMode = "never"`, start the worker with `--no-dax`, and omit the SHMEM
requirement.

The configured boot path requires 4 KiB host and guest pages, native KVM, and
`--disable-sandbox`. Guests that ask the host for metadata also need access to
`/dev/vhost-vsock`. The boot path trusts host workers. Use the matching
architecture's kernel and bundle. ARM64 uses the same package recipes but has no
native runtime validation yet.

`--private-ram-seal` protects reported pages without merging. Use
`--private-ram-mergeable` for KSM eligibility with an enabled host scanner. See
[sealing](guest-seal.md), [interfaces](architecture.md) and
[validation coverage](validation.md).
