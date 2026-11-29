# crosvm patch ownership

These patches apply to the single crosvm revision in the root lock. Both Linux
architectures use the same ordered series.

| Patch | Ownership                                                                    |
| ----- | ---------------------------------------------------------------------------- |
| 0001  | Sealable guest memory and read-only KVM slots                                |
| 0002  | Guest report validation, and the seal and KSM transition                     |
| 0003  | Device access boundaries, deferred activation, and virtio-fs DAX negotiation |
| 0004  | Linux VMM configuration and wiring                                           |

The patches are ordered, dependent review groups. Apply the complete series.
