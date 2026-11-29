# Snix patch series

The package applies the numbered files under `series/` to the Snix revision
recorded in the flake lock. The series covers FUSE inode lifetimes, DAX
materialization through BlobEngine, vhost-user shared memory, in-NAR fsmeta
policy, and immutable shared metadata indexes. Changes to Cargo.lock and the
generated Cargo.nix accompany the vhost dependency upgrade.

The Linux virtio-fs CLI builds also apply two dependency patches:

- `vhost/` corrects the SHMEM feature bit to bit 22 for vhost 0.16.0.
  Crosvm uses this bit for the shared-memory protocol. Both peers still need
  a backend request channel and a shared-memory region to install a mapping.
- `fuse-backend-rs/` makes version 0.14.0 advertise FUSE 7.36, which is
  required for Linux to interpret the extended init and per-inode DAX fields.

The DirectoryService gRPC drain fix is already in the Snix base. See the
[Milestone 0 audit](../../../docs/milestone-0-audit.md) for the prior stack and
upstream evidence.
