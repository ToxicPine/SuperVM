# Snix storage and sharing

`nix build .#snix` produces one `bin/snix` executable for x86_64 or ARM64 Linux,
from [one recipe](package.nix) and Snix revision
`1ec7a4a4666342e07b7eb9eaf90fa9913ec8fd92`.

- `snix store` imports closures, runs the store daemon, builds indexes and
  serves files over virtio-fs.
- `snix supervm metadata` answers Nix store queries, read-only.

See the [launch recipe](../README.md#run-it) and
[interfaces](../docs/architecture.md).

## Views

`snix store virtiofs` and `snix supervm metadata` each serve one view of the
store:

- `--whole-store`: every path, including paths imported later.
- `--closure-root /nix/store/…`, repeatable: the reference closure of those
  paths as it was at startup. The roots must already be imported.

A closure view limits lookups, inode access, mappings, listings and Nix queries
alike. Both views refuse a query for a path with the right hash and the wrong
name.

One `snix supervm metadata --whole-store` listener serves every whole-store
guest. It listens on a Unix socket path or `vsock:2:PORT`, never TCP, does not
identify its callers and refuses every write. A guest confined to a closure
normally reads its metadata from its boot bundle and needs no listener; see
[connecting a guest](../docs/architecture.md#connecting-a-guest-to-snix). A
`--closure-root` listener costs about 3 MiB when idle.

## Choosing files to share

A package selects its DAX files in `$out/nix-support/fsmeta`:

```text
snix.dax bin/example
user.example=bWV0YWRhdGE= share/example.data
```

Each line is `name[=base64value] path`, with the path relative to the package
root. `user.*` entries set extended attributes; other `snix.*` names are
reserved. The file is part of the NAR, so the NAR hash and signatures cover it.
An invalid declaration selects nothing.

The guest's mount mode and the worker's options decide which files are mapped:

| Guest mount  | Worker option          | Files mapped                            |
| ------------ | ---------------------- | --------------------------------------- |
| `dax=always` | `--dax-allow-unmarked` | Every regular file                      |
| `dax=inode`  | none                   | Declared files and those policy selects |
| `dax=never`  | `--no-dax`             | None; all files use ordinary reads      |

Operator policy selects or excludes files by digest, without rebuilding their
packages: `--dax-allow-digest`, `--dax-deny-digest` and `--dax-policy-file`. A
denial wins in every mode. `snix store dax-policy-explain` shows the decision
for one digest.

Writable mappings are rejected. Choosing files and cache domains controls what
is shared; it does not remove cache side channels from the files that are.

## DAX backing cache

Workers write verified file contents, named by digest, to
`/dev/shm/supervm-UID/domain-default`. Workers using one cache map the same
files, which is what shares their pages between guests.
`--dax-cache-domain NAME` selects a separate cache, and `--dax-backing-dir DIR`
moves it.

The cache is tmpfs, so it uses RAM or swap, and has no cap by default.
`--dax-cache-max-bytes` sets one; give every worker in a domain the same value.
Entries live in four generation directories. New entries, and old ones that are
requested again, join the newest. Once it holds a quarter of the cap, the oldest
generation is deleted, so files in use stay and the rest age out.

The cap limits what is kept for sharing, not memory:

- Reaching it never fails a request.
- Eviction removes a file's name, not its contents. A VMM that mapped the file
  keeps those pages, and the next guest to want it loads a second copy. A cap
  below what your guests read therefore costs memory.
- A file larger than the cap is served alone in the cache, with a warning.
- A file that cannot be added to the cache is served unshared.

`--dax-max-blob-bytes` keeps larger files out of the cache; under `dax=inode`
they use ordinary reads. `--dax-window-size` sets the guest's mapping window.
See [open cache work](../docs/development.md#dax-cache).

To inspect or empty a cache:

```sh
snix store dax-cache-prune "$cache"                    # count entries
snix store dax-cache-prune "$cache" --all-vms-stopped  # delete them
```

Both refuse to run while a worker has the cache open. Stop the VMMs too before
deleting, because a VMM keeps its mappings after its worker exits. The Snix
store is not touched.

## Metadata indexes

`snix store index PATH` writes an immutable index of the store's inode metadata.
Workers given it with `--metadata-index PATH` or `SNIX_METADATA_INDEX` map one
shared copy instead of each building their own. A worker serving a closure
exposes only that closure from the index, and serves paths the index lacks from
the store.

Write a new file for each generation; never edit or truncate one in use. An
index is limited to 256 MiB.

## Source

- [`cli-supervm/`](cli-supervm/): the executable and the metadata command.
- [`supervm-fs/`](supervm-fs/): the DAX cache, policy loading and index
  building.
- [`patches/`](patches/README.md): the changes to Snix itself, and how to
  regenerate them.

The root flake checks `snix-castore-fs`, `snix-store-cli` and `snix-supervm-fs`;
the package build runs the application crate's tests. See
[tests](../tests/README.md) for end-to-end validation.
