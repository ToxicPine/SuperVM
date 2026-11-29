# crosvm patch ownership

These patches apply to the single crosvm revision in the root lock.
Both Linux architectures use the same ordered series.

| Patch | Ownership |
| --- | --- |
| 0001 | Private memory and KVM slots; kernel loading and embedded layout |
| 0002 | Report validation, one-way sealing, and the VM control transition |
| 0003 | Device access boundaries and virtio-fs DAX window negotiation |
| 0004 | Linux VMM configuration, wiring, CID reservations and Snix probe |
| 0005 | Guest-selected private remapping and deferred virtio activation |

The earlier incremental series is in Git history and the milestone audit.
These are dependent review groups, not independently selectable variants.
