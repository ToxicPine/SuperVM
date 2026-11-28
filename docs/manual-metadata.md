# Manual Snix metadata handoff

This is the metadata part of a manual boot, not a complete boot recipe.
It requires Linux vsock, the patched Snix CLI, and a realized guest boot
bundle. Ingest the bundle's system closure before starting the listener.
Use the same closure root for the virtio-fs worker and metadata listener.
If running both against a shared store, point both at the same host storage
services; do not open a database exclusively held by another process.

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
python3 super/boot/private-initrd.py \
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
`bash tests/private-initrd.sh`. This procedure has not been exercised with
an actual Linux guest here.
