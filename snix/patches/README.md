# Snix patch ownership

The package applies `series/` to the single Snix revision in the root lock
on both Linux architectures.

| Patch | Ownership |
| --- | --- |
| 0001 | Cargo and generated Nix workspace dependency data |
| 0002 | Castore filesystem, inode leases, DAX and shared indexes |
| 0003 | Snix closure snapshots and scoped read-only Nix protocol |
| 0004 | Storage commands, verified closure ingestion and virtio-fs CLI |
| 0005 | Metadata/control commands, readiness and worker lifecycle |

The numbered groups are ordered and not independently selectable. The
earlier incremental history remains available in Git.

The Linux package also applies separate dependency patches:
`vhost/` corrects the SHMEM bit to 22 for vhost 0.16.0, while
`fuse-backend-rs/` advertises FUSE 7.36 for extended init and per-inode
DAX fields. The DirectoryService gRPC drain fix is already in the pinned
base.
