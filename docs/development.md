# Open work

These are pending changes, not current CLI guarantees. See
[architecture](architecture.md) for implemented behavior and
[validation](validation.md) for tested coverage.

## Per-guest file endpoints

In the 32-guest benchmark each guest's `snix store virtiofs` process held about
8 MiB of its own when idle, and 24 MiB with `--no-dax`. Measure what it holds,
with and without `--metadata-index`, before changing how endpoints are
structured.

## Guest memory

Each further benchmark guest costs 123 MiB, of which about 109 MiB is guest RAM.
The prototype measured 98 MiB at commit
[2f8691e](https://github.com/ToxicPine/SuperVM/commit/2f8691eb8da0cc0f19e9b1621a6e84ae3cd0f1e8).
The difference has not been traced.

## DAX cache

The cap bounds the files kept for later guests, and files that guests still map
are kept outside it. Once unmapped, such a file stays until the next generation
retires or the next worker starts, which in an idle cache domain can be long.
Releasing it at once needs the endpoint to learn of each unmap. A guest that
unmounts its store and keeps running holds its mappings, because Linux sends no
unmap requests at unmount.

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

## Ownership and validation

Move remaining product-specific CLI composition out of upstream patches into the
application crate. Keep generic backing hooks, inode validation and protocol
support independently reviewable. Measure local gRPC and worker overhead before
changing service ownership or caching.

The [benchmark](../bench/README.md) measures fleet memory and first boot. Its
totals include the page cache of the store's files on disk, which came to 54 MiB
in one 32-guest run and 146 MiB in another. Add cold and warm file reads,
concurrent VM churn and native ARM64 coverage. Native builds and the small KVM
fixture do not establish full guest support or parity.
