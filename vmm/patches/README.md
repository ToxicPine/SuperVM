# crosvm patch ownership

These patches apply to the single crosvm revision in the root lock.
Both Linux architectures use the same ordered series.

| Patch | Ownership |
| --- | --- |
| 0001 | Private memory, KVM slots, and adjacent-region kernel loading |
| 0002 | Guest report validation, and the seal and KSM transition |
| 0003 | Device access boundaries, deferred activation, and virtio-fs DAX negotiation |
| 0004 | Linux VMM configuration, wiring, CID reservations and Snix probe |

The earlier incremental series is in Git history and the milestone audit.
These are dependent review groups, not independently selectable variants.
