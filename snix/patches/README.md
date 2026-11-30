# Snix patch ownership

The package applies `series/` to the single Snix revision in the root lock on
both Linux architectures.

| Patch | Ownership                                                                  |
| ----- | -------------------------------------------------------------------------- |
| 0001  | Cargo workspace membership and generated dependency data                   |
| 0002  | Castore filesystem, inode leases, DAX backing hook and shared index reader |
| 0003  | Closure snapshots and a read-only Nix protocol over any store view         |
| 0004  | Storage commands, verified closure ingestion and virtio-fs CLI             |
| 0005  | Directory inodes allocated as lookups and listings reach them              |

Apply the complete numbered series in order.

The recipe copies [`../cli-supervm/`](../cli-supervm/) and
[`../supervm-fs/`](../supervm-fs/) into the patched workspace at
`snix/cli/supervm` and `snix/supervm-fs`. If a manifest changes, stage both
crates there before updating the workspace lockfile and running
`crate2nix generate --all-features` and `nixfmt Cargo.nix` in the Snix
workspace. Record the workspace changes in patch 0001.

The Linux package also applies separate dependency patches: `vhost/` corrects
the SHMEM bit to 22 for vhost 0.16.0, while `fuse-backend-rs/` advertises FUSE
7.36 for extended init and per-inode DAX fields, and reports the length of its
`FUSE_DESTROY` reply.
