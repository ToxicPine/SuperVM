# Open work

These are pending changes, not current CLI guarantees. See
[architecture](architecture.md) for implemented behavior and
[validation](validation.md) for tested coverage.

## Per-guest file endpoints

Each guest's `snix store virtiofs` process held 16 to 21 MiB when idle in the
three-guest measurement, 46 MiB for the one that filled the cache, and about 95
MiB with `--no-dax`. That is still the largest per-guest cost outside the VM
itself, and about what kernel sealing saves. Measure what it holds, with and
without `--metadata-index`, before changing how endpoints are structured. The
store daemon held 190 to 300 MiB after importing the example's closures.

At poweroff the guest logs `virtio-fs: response too short (0)`: the endpoint
reports its `FUSE_DESTROY` reply as empty. Harmless, and worth fixing.

## DAX cache

The cache evicts by generation, so the cap bounds the files kept for sharing. It
does not bound memory: a VMM keeps the pages of an evicted file it has mapped.
With a 64 MiB cap and one example guest, the cache directory held 47 MiB while
the VMM mapped another 138 MiB of evicted files. Report resident tmpfs memory,
including files with no remaining name, separately from the cache's logical
size.

A file is fetched whole and verified before its first mapping. Materializing
only the requested ranges would shorten that wait and the cache's footprint for
large files, but each range would then need verifying against the store's chunk
digests rather than one whole-file digest. That design is not settled.

A request for a blob that another request is fetching waits for it, for up to 75
seconds, instead of returning an error. That holds a filesystem thread for as
long as the fetch takes.

## Boot time and VMM details

The example boots in about 24 seconds, most of it console output through a
polled serial port; `systemd.show_status=false` brings that to about 7 seconds.
The prototype ran crosvm with `--balloon-page-reporting`, which the current
recipe does not and which is untested here.

## Ownership and validation

Move remaining product-specific CLI composition out of upstream patches into the
application crate. Keep generic backing hooks, inode validation and protocol
support independently reviewable. Measure local gRPC and worker overhead before
changing service ownership or caching.

Restore a small benchmark in the spirit of the prototype's `bench/`: fleet
memory with shared pages counted once, cold and warm file reads, and boot time.
Add concurrent VM churn and native ARM64 coverage. Native builds and the small
KVM fixture do not establish full guest support or parity.
