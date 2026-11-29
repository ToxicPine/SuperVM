# Snix virtio-fs DAX

This flake packages a pinned Snix with virtio-fs DAX support. It is intended to
share only selected Nix store files across VMs: marked files are materialized
by content digest and mapped from one host cache, while unmarked files continue
through ordinary reads.

The default build uses crosvm's standard vhost-user shared-memory protocol,
per-inode DAX, and a shared, mmapable metadata index. The source is pinned to
Snix revision
`1ec7a4a4666342e07b7eb9eaf90fa9913ec8fd92`.

## Behavior

- `--dax-backing-dir DIR` gives `snix store virtiofs` and
  `snix castore virtiofs` a host-file cache for DAX mappings.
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
nix build ./flakes/snix#snix
```

The flake exposes build candidates for `x86_64-linux` and `aarch64-linux`. It also exposes the Snix
libraries and `lib.depotFor` for consumers that need the full patched depot.

## Checks

Run `nix flake check path:./flakes/snix` on the target host, or build a
specific check with `nix build --no-link path:./flakes/snix#checks.<system>.castore-fs`.
The castore filesystem check includes the pinned CA bundle for HTTPS channel
tests. On Linux it enables `virtiofs` and uses the same FUSE and vhost ABI
patches as the CLI; on Apple Silicon it exercises the portable filesystem
and DAX cache logic only. This check does not boot a VM or test mapping a DAX
window over vhost-user.

## Overlay use

```nix
{
  inputs.snix-super.url = "path:./flakes/snix";

  outputs = { nixpkgs, snix-super, ... }: {
    nixosConfigurations.host = nixpkgs.lib.nixosSystem {
      modules = [
        {
          nixpkgs.overlays = [ snix-super.overlays.default ];
        }
      ];
    };
  };
}
```

The overlay replaces `pkgs.snix` with the default package.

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
each daemon. SuperVM sets it automatically and keeps the generated index on its
runtime tmpfs.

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
evaluation-only source-system override from this directory:

```sh
nix eval --raw --impure --expr '
  let
    f = builtins.getFlake ("path:" + toString ./.);
    target = "x86_64-linux";
    depot = f.lib.depotForSourceSystem builtins.currentSystem target;
  in (f.lib.snixCliFor depot f.inputs.nixpkgs.legacyPackages.${target}).drvPath'
```

This applies the patches on the evaluation host. The resulting package
still targets Linux and requires a Linux builder; evaluation does not
validate the Linux Rust code or runtime behavior.
