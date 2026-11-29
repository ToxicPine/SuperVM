# Snix virtio-fs DAX

The root flake packages a pinned Snix with virtio-fs DAX support. It is intended to
share only selected Nix store files across VMs: marked files are materialized
by content digest and mapped from one host cache, while unmarked files continue
through ordinary reads.

The default build uses crosvm's standard vhost-user shared-memory protocol,
per-inode DAX, and a shared, mmapable metadata index. The source is pinned to
Snix revision
`1ec7a4a4666342e07b7eb9eaf90fa9913ec8fd92`.

## Behavior

- `--dax-backing-dir DIR` gives `snix store virtiofs` a host-file cache for DAX mappings.
- Identical blobs use the same cached file, so VMs map the same page-cache
  pages rather than maintaining per-VM copies.
- Store paths can declare DAX eligibility and extended attributes in
  `nix-support/fsmeta`. The host rejects mappings of unmarked files unless
  the operator selects `dax=always`, which passes `--dax-allow-unmarked`
  to the store worker.
- Missing, invalid, unreadable, or oversized metadata is ignored. Unmarked
  files remain non-DAX.
- `snix store index PATH` builds an immutable index over the served store.
  Virtio-fs daemons read the path from `--metadata-index` or
  `SNIX_METADATA_INDEX` and share its read-only pages through the host page
  cache.
- Without a configured cache, mapping requests return `ENOSYS` and guests fall
  back to normal reads.
- The cache verifies each new backing file's BLAKE3 digest and declared size
  before publishing it.

Because `nix-support/fsmeta` is part of the store path, its policy travels with
the NAR and is covered by the NAR hash and existing signatures.

## Package

The flake exposes one Snix composition: FUSE inode eviction, crosvm's
`SHMEM_MAP` transport, per-inode DAX, declared attributes, and the shared
metadata index. There are no non-index or alternate-transport package variants.

```sh
nix build .#snix
```

Run from the repository root on either Linux architecture. Both use the
same [recipe](package.nix), lockfile, and patch stack. The root flake's
`overlays.default` also supplies it as `pkgs.snix`.

## Checks

Use `nix build --no-link .#checks.<system>.snix-castore-fs`. On Linux this
check enables virtio-fs and uses the package's FUSE and vhost ABI patches.
On Apple Silicon Darwin it only exercises portable filesystem and DAX cache
logic. Neither runs a VM or validates guest DAX mappings.

## Running

The SuperVM package installs one native executable, `bin/snix`. `snix store`
(ingestion, indexing, storage services, and Linux virtio-fs) and `snix nix-daemon`
(the Nix protocol and host control probe) dispatch in-process without
`SNIX_LIBEXEC_PATH` or an executable wrapper. Running two serving commands
still starts two processes; this does not unify their service instances or make
host control registration create endpoints. Unrelated upstream CLI commands
are not included in this package.

```sh
snix store virtiofs \
  --closure-root "$root" \
  --dax-backing-dir /var/cache/snix/dax \
  --metadata-index /run/user/1000/supervm-v2/metadata.v1.index \
  --tag snix \
  /run/snix-store.sock
```

`$root` must be an ingested, host-authorized `/nix/store/…` path. The
virtio-fs command requires at least one closure root and cannot expose the
whole store by omission.

`SNIX_METADATA_INDEX` supplies the same value without repeating the flag for
each daemon. Publish a fresh immutable index rather than modifying a file used
by a running worker.

`--tag` advertises the virtio-fs tag
that crosvm should mount.

## Declaring per-inode DAX

Each line in `nix-support/fsmeta` has this form:

```text
name[=base64value] <path, to end of line>
```

For example:

```text
snix.dax bin/example
user.example=bWV0YWRhdGE= share/example.data
```

`snix.dax` marks a file for DAX. `user.*` entries are served as extended
attributes; other `snix.*` names are reserved for Snix policy. Blank lines and
`#` comments are ignored, and an empty path refers to the tree root.

See [patches/README.md](patches/README.md) for patch ordering, transport details,
the metadata design, and the patch-development workflow.

To inspect a Linux package derivation without a Linux builder, use the
evaluation-only source-system override from the repository root:

```sh
nix eval --raw --impure --expr '
  let
    f = builtins.getFlake ("path:" + toString ./.);
    target = "x86_64-linux";
    build = f.lib.supervm.snixBuild;
    depot = build.depotForSourceSystem builtins.currentSystem target;
  in (build.cliFor depot f.inputs.nixpkgs.legacyPackages.${target}).drvPath'
```

This applies the patches on the evaluation host. The resulting package
still targets Linux and requires a Linux builder; evaluation does not
validate the Linux Rust code or runtime behavior.
