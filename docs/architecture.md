# SuperVM architecture

SuperVM reduces two sources of duplicated memory across NixOS guests, including
guests running different packages and services.

1. **Kernel text.** Guests running the same kernel each hold identical machine
   code. The guest reports which pages can become permanently read-only, and the
   VMM protects them before allowing the host to merge identical pages.
2. **Package contents.** Guests using the same packages ordinarily cache their
   files separately. Snix serves selected files from shared host memory that
   guests can map directly.

Each guest still executes its own kernel and keeps its writable RAM, writable
Nix store and application state private.

## How the pieces fit

SuperVM ships two host executables, crosvm and Snix. The patched guest kernel
participates in both sharing mechanisms.

| Piece            | Kernel text sharing                                                                 | Package file sharing                                                                                    |
| ---------------- | ----------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------- |
| **crosvm VMM**   | Validates the guest report, enforces read-only memory, and enables KSM eligibility. | Provides the virtio-fs device and maps backing files into the guest's DAX window.                       |
| **Guest kernel** | Reports text pages after their boot-time changes are complete.                      | Uses per-file DAX and allocates mapping metadata on demand.                                             |
| **Snix**         | No role.                                                                            | Serves the store or one closure, applies sharing policy, and maintains content-addressed backing files. |

The NixOS modules configure the host services and guest store mounts. The
[example](../example/) builds a guest and shows how to compose the two binaries.

## Sharing kernel text

Kernel code changes during boot as Linux adapts to the available CPU and
hardware. Once those changes are complete, the patched guest kernel reports the
physical address ranges it can keep immutable. Its configuration disables
runtime patching features that would change those ranges, and its report
excludes text that still needs to change.

crosvm checks that the ranges describe valid guest RAM and pauses every vCPU. It
copies the selected pages into private anonymous backing and makes them
read-only in both the host mappings and KVM. It removes the old copies from the
shared RAM backing before activating device queues. Backends therefore receive
RAM descriptors for the remaining writable memory, without access to the new
private pages. This one-way transition is **sealing**.

With kernel sharing enabled, crosvm marks only those sealed pages eligible for
**Kernel Samepage Merging (KSM)** before resuming the guest. The host scanner
can then merge identical pages across VMs. Enforced read-only access prevents
guest writes from triggering copy-on-write on those pages. The costs include the
one-time sealing transition and scanning the eligible pages; arbitrary writable
guest memory stays outside KSM.

Sealing can also run without KSM. See the [boot-seal contract](guest-seal.md)
for the protocol, kernel requirements and failure behavior.

## Sharing package contents

Preparation imports the guest's **closure** into Snix: its NixOS system and
every store path it depends on. At runtime, Snix exposes the store, or only that
closure, as a read-only **virtio-fs** filesystem. The guest combines it with a
private writable upper store, so installing or changing private software does
not change another guest's store.

For files selected for **direct access (DAX)**, Snix materializes verified
contents into a tmpfs cache keyed by content digest. crosvm maps those backing
files into the guest's DAX window. Guests using the same cache entry then access
the same physical pages, avoiding separate guest page-cache copies. Unselected
files use ordinary filesystem reads. A byte cap on the cache evicts the files
mapped least recently; see [the cache](../snix/README.md#dax-backing-cache).

### Policy follows the file

Packages can select individual files through `nix-support/fsmeta`. Operators can
also supply policy for existing packages. In `dax=inode` mode, these decisions
control which files are eligible for DAX. The example uses explicit `dax=always`
to allow unmarked files too. Explicit denials override allowances in both modes.

Snix advertises eligibility per inode—the filesystem's identifier for a file—and
checks it again when the guest requests a mapping. It rejects writable mappings.
Access is separate: sharing policy never exposes a file outside the view its
file endpoint serves.

Workers in the same **cache domain** use the same backing files. Separate
domains use separate files, even for identical contents. Policy selects what may
be shared; domains select which guests share those cached pages. See
[Snix policy and cache management](../snix/README.md).

### Keep the bookkeeping shared or small

Workers can map one immutable metadata index instead of each keeping its own
copy of the filesystem's metadata. A worker serving one closure still restricts
indexed access to it. Publish a new index file for changes; never modify one
that workers are using.

Inside the guest, 64 KiB DAX allocation units reduce wasted window space for
small files. Mapping descriptors and page metadata are allocated on demand and
reclaimed as ranges are freed, rather than charging the guest for the entire
unused window.

## Connecting a guest to Snix

A guest needs two things from the shared store, and they arrive separately:

- **Files** come over a vhost-user virtio-fs socket, attached through crosvm's
  generic `--vhost-user` option. The shared-memory protocol carries DAX mapping
  requests. One `snix store virtiofs` process serves one guest.
- **Nix metadata** tells the guest's Nix which store paths exist and how they
  depend on each other. File access alone does not answer that.

crosvm knows nothing of stores or closures. It supplies devices: the virtio-fs
frontend, and a vsock device when the guest asks the host for metadata.

What a guest may see is decided where its files are served. There are two
arrangements:

|                 | Shared store                                                            | Own closure                               |
| --------------- | ----------------------------------------------------------------------- | ----------------------------------------- |
| Files           | `snix store virtiofs --whole-store`                                     | `snix store virtiofs --closure-root …`    |
| Metadata        | One `snix supervm metadata --whole-store` listener on a host vsock port | A Nix database built with the boot bundle |
| Guest module    | `lowerStoreMetadata = "host"`, the default                              | `lowerStoreMetadata = "bundle"`           |
| Per-guest host  | crosvm and a file endpoint                                              | crosvm and a file endpoint                |
| Guest transport | `--vsock CID`                                                           | None                                      |

In the shared arrangement, every guest dials host CID 2 on one fixed port, 5000
unless configured otherwise. Nix speaks to a Unix socket, so systemd in the
guest starts a `socat` relay for each connection. The listener is read-only and
treats every client as untrusted. It does not check which guest is calling,
because every guest gets the same answers: any guest can read any store path, as
with a shared `/nix/store`.

In the own-closure arrangement, the file endpoint exposes only the reference
closure of its roots, for lookups, listings, inode operations and mappings. The
guest's Nix reads a read-only database listing exactly its system's paths. The
bundle builder creates that database and passes its store path on the kernel
command line, because a system cannot contain a database that lists itself. No
host service answers queries for such a guest, and it needs no vsock device.

The two views must agree: metadata naming a path that the file endpoint hides
makes Nix trust a path it cannot open. `snix supervm metadata --closure-root`
serves one closure from a listener, for guests that share a closure and want
live host metadata.

### CIDs and launch locks

A vsock CID names a transport endpoint. Nothing grants access by CID, so reusing
one after its guest has gone is harmless. Two running guests cannot hold the
same CID, but Linux refuses the second only when that guest activates its
device: the VM is already running by then, and carries on with a vsock device
that never works. A launcher should therefore take an exclusive `flock` on a
per-CID file around everything it starts for a guest. The collision then fails
before anything starts, and the number stays taken until the guest's last
process has exited. The host module's `sharedCidPool` provides such files for
all users in `/run/supervm-cids`.

## Process ownership and trust

Two executables run several processes: a storage daemon and a metadata listener
for the host, and a file endpoint and crosvm for each VM. The operator owns
their lifetimes, views, cache domains and state disks. The shared-store setup
connects serving processes to storage over local gRPC; direct local composition
requires exclusive database ownership.

The private-memory VMM path currently requires `--disable-sandbox`. Host workers
and same-UID processes are trusted. Closure filtering and cache domains do not
isolate a compromised same-UID host process. Read-only sealing prevents writes
through protected paths, but shared-page equality, timing and cache side
channels remain possible.
