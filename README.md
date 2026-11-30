# SuperVM

<!-- prettier-ignore -->
> [!WARNING]
> Experimental and unaudited. Making guest kernel code read-only so it can be
> shared currently requires running crosvm with `--disable-sandbox`, and every
> host process that serves a guest is trusted.

SuperVM is an aggressively memory-optimized runner for heterogeneous VMs.
SuperVM VMs can run different packages, services, etc, but must use NixOS.
Common Nix packages live in a shared content-addressed store, and selected files
are cached once in shared memory across guests that share a cache.

Yet, each guest retains its own kernel, distinct writable Nix store, and state
that is invisible to every other guest.

## Why this exists

VM and container design is a search for better trades between isolation and
cost. For a provider of personal agents, such as Meta's Muse or OpenAI's Dots,
memory is the cost that limits how many fit on a server. Each agent's computer
is mostly idle, so guests can take turns on the CPUs, but an idle guest still
occupies its memory.

Much of that memory is duplicated between VMs on the same server: each holds its
own copy of the same kernel and files. Keeping one copy for all of them is easy
when the VMs are identical and hard when they differ. Personal agents' computers
differ, because each installs and runs what its owner needs. SuperVM
deduplicates what differing guests still have in common: each runs its own NixOS
configuration, and they share the store files they both use.

It also chooses what is shared: per file, plus read-only kernel text. Guests
share what they could all read anyway and keep secret-dependent code private.

## Why it is so efficient

Firstly, guests running the same kernel share one host copy of its code. During
boot, each guest tells the VMM which pages hold finished kernel text. The VMM
makes those pages permanently read-only, which SuperVM calls sealing, and only
then lets the host's Kernel Samepage Merging (KSM) merge the identical copies.
KSM never sees the rest of guest memory, so it spends no CPU scanning data that
keeps changing, and other guests can't detect a guest's private data through
deduplication. Merged kernel code can't be written either, which blocks the
usual deduplication attack of writing to a page and timing the copy.

Secondly, guests that share a file cache read each selected file from a single
host copy. Snix serves every guest's packages from one content-addressed store,
and selected files are mapped straight from the cache instead of being copied
into each guest. Selection is per file: packages can declare it, the host's
sharing policy can override it, and all other files are read normally.

This lets you keep secret-dependent code, such as cryptography, unshared. A
guest can time the CPU cache to see which parts of a shared file another guest
reads, and only an unshared copy prevents this. Anything you share is exposed,
which can leak secrets such as encryption keys.
[How the pieces fit](docs/architecture.md) explains both mechanisms.

### How much memory it saves

![Aggregate memory usage by VM count](media/memory_consumption.png)

Idle 512 MiB minimal NixOS guests at 1, 4 and 32 VMs, with shared pages and host
services counted once. The crosvm bars are the same guest and kernel on crosvm
without SuperVM's patches, each guest reading its store from a disk image.
Measured by the [benchmark](bench/README.md) on one x86_64 host on 2026-11-30.

At 32 guests:

| Guests                                          | Host memory | Each further guest |
| ----------------------------------------------- | ----------- | ------------------ |
| SuperVM, sharing files and kernel text          | 4,260 MiB   | 125 MiB            |
| SuperVM, each guest confined to its own closure | 4,365 MiB   | 127 MiB            |
| SuperVM with sharing off                        | 7,180 MiB   | 222 MiB            |
| crosvm without the patches                      | 6,812 MiB   | 212 MiB            |

## Software architecture

- `crosvm` boots and runs a VM. It owns guest memory, sealing, virtual devices,
  and VM control.
- `snix` prepares and serves the shared store. It imports Nix closures, serves
  files and Nix metadata to guests, and manages the shared file cache.

## Run it

You need an x86_64 or ARM64 Linux host with Nix flakes, KVM, and read-write
access to `/dev/kvm` and `/dev/vhost-vsock`. ARM64 should work but has never
been tested. Run everything from this checkout.

The steps build the example guest, import it into the shared store, and boot it.
The first build compiles the guest kernel. After that, building, importing and
booting take about a minute.

### 1. Start the shared store

```sh
nix develop
```

This puts `crosvm` and `snix` on your `PATH`. Start the two host services in one
terminal and leave them running:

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

The first service is the store. The second answers every guest's Nix queries
about it, on host vsock port 5000. Ctrl-C stops the second; `kill %1` then stops
the store.

On a NixOS host you can skip this step by importing the
[host example](example/host/default.nix). It installs the tools, adds a
`vmrunner` user with the device access, and provides both services to that user:
`systemctl --user start supervm-metadata.service`.

### 2. Build the guest and import it

Use a second `nix develop` terminal for the remaining steps. The
[guest example](example/guest/configuration.nix) is a minimal NixOS system; edit
it to choose your packages and services.

```sh
nix build ./example --out-link boot-artifacts
bundle=$(readlink -f boot-artifacts)
root=$(readlink -f "$bundle/system")

store="grpc+unix:$XDG_RUNTIME_DIR/supervm-store/store.sock"
export BLOB_STORE_ADDR="$store" CHUNK_STORE_ADDR="$store"
export DIRECTORY_SERVICE_ADDR="$store" PATH_INFO_SERVICE_ADDR="$store"

nix path-info --json --json-format 1 --recursive "$root" |
  snix store upload reference-graph -
```

Importing precaches the system and everything it depends on in the shared store,
so Snix can serve every file the guest needs from its first boot, with nothing
to evaluate, build or download at launch. This also keeps preparation out of
boot time and memory consumption measurements.

### 3. Launch the guest

Create a private state disk and choose a vsock CID, the number that identifies
this guest's connections on the host:

```sh
umask 077
work=$(mktemp -d)
truncate -s 4G "$work/state.img"
mkfs.ext4 -q "$work/state.img"
tag=$(jq -er '.virtiofsTag' "$bundle/boot.json")
cid=1024
```

Then start the guest's file endpoint and boot:

```sh
(
  flock -n 9 || { echo "CID $cid is in use" >&2; exit 1; }

  snix store virtiofs --whole-store --tag "$tag" \
    --dax-allow-unmarked --dax-cache-domain example \
    --dax-cache-max-bytes 536870912 \
    --ready-file "$work/fs.ready" "$work/fs.sock" &
  until [ -e "$work/fs.ready" ]; do sleep 0.1; done

  crosvm run -m 1024 -c 2 --serial type=stdout,console=true,stdin=true \
    -p "$(cat "$bundle/cmdline")" -s "$work/crosvm.sock" \
    --block "$work/state.img,ro=false,o_direct=false" \
    --vhost-user "type=fs,socket=$work/fs.sock" --vsock "$cid" \
    --require-fs-shmem "$work/fs.sock" \
    --disable-sandbox --private-ram-seal --balloon-page-reporting \
    --initrd "$bundle/base-initrd" "$bundle/kernel"
  wait
) 9>"$XDG_RUNTIME_DIR/supervm-cid-$cid.lock"
```

The guest logs in as root on this terminal. Run `poweroff` to stop it. crosvm
then exits and the file endpoint stops with it, printing a `WaitDaemon` error
that is expected.

`flock` holds a lock file for the CID until every process started inside the
parentheses has exited. A second launch with the same CID then stops at once.
Without the lock it would boot, with a vsock device that never works.

`--balloon-page-reporting` lets the guest return memory it has freed to the
host, which otherwise keeps every page a guest has ever touched.

Keep `state.img` and pass it again to preserve the guest's changes. To run
another VM, give it its own work directory, state disk and CID. Guests started
with the same `--dax-cache-domain` share file pages.

`--dax-cache-max-bytes` caps the files kept in a cache domain for sharing. A
full cache forgets the files mapped least recently; it never refuses a guest. A
guest that already maps a forgotten file keeps it, and the next guest to need it
loads a second copy, so a cap below what your guests read costs memory instead
of saving it. The example reads about 200 MiB. See the
[launch guide](docs/running.md) for readiness checks, updates and host
requirements.

### Give a guest only its own closure

The guest above can read every path in the shared store, and asks the shared
metadata service about them. To confine a guest to its own system, build it with
a database of its own paths and serve it nothing else:

```sh
nix build ./example#isolated --out-link boot-artifacts
bundle=$(readlink -f boot-artifacts)
root=$(readlink -f "$bundle/system")
paths=$(readlink -f "$bundle/lower-store-state")

nix path-info --json --json-format 1 --recursive "$root" "$paths" |
  snix store upload reference-graph -
```

Launch it as in step 3 with two changes. Give `snix store virtiofs` the options
`--closure-root "$root" --closure-root "$paths"` in place of `--whole-store`,
and remove `--vsock "$cid"` from crosvm. This guest cannot see any other store
path, has no vsock device, and uses no host service except the store. Both kinds
of guest can run side by side.

## Choose what to share

The example shares every file (`dax=always`). For selective sharing, build with
`dax=inode`, which shares only files selected by package declarations or by the
host's sharing policy. A package can include `$out/nix-support/fsmeta` with
lines such as:

```text
snix.dax bin/example
```

Paths are relative to the package root. Stock nixpkgs packages declare nothing,
so `dax=inode` shares no files until you add declarations or policy. Use
`dax=never` for ordinary reads. Explicit policy denials apply in every mode. See
[Snix storage and sharing policy](snix/README.md) for cache sizing, policy
configuration, and metadata indexes.

For kernel pages, `--private-ram-seal` makes the reported pages read-only.
`--private-ram-mergeable` also lets the host merge them, which needs the KSM
scanner running (`echo 1 | sudo tee /sys/kernel/mm/ksm/run`). Use it only for
guests you trust to choose those pages. See [boot sealing](docs/guest-seal.md)
for the transition and host requirements.

## Working on SuperVM

[`vmm/`](vmm/) and [`snix/`](snix/) contain the two components.
[`guest/`](guest/) contains the guest kernel patches and store integration.
[`example/`](example/) contains separate host and guest examples; [`nix/`](nix/)
contains host integration.

See the [architecture](docs/architecture.md) for component interfaces and
[tests](tests/README.md) for checks.
