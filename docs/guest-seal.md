# Guest-reported sealing: VMM contract

The guest reports the ranges it wants frozen. The report does not require
a content hash or proof that the contents are executable. The VMM owns
the write-protection guarantee. In particular, it never opts a range
into KSM merely because the guest promised not to write it.

The current x86 implementation does not yet consume this report. Its
private anonymous mappings and KVM slots are selected before boot from a
kernel range artifact; the guest sends a one-way signal without ranges.

## Candidate memory and policy

The VMM must authoritatively know which RAM can be protected. Start with
dedicated candidate RAM outside the memory exported to devices, with
stable GPAs and a documented boot placement contract. The guest chooses
which complete protection units in that arena to seal. Do not accept
arbitrary ordinary RAM: existing exports may retain writable aliases or
pin memory even after a KVM slot is changed. Sealing a subrange of an
exported slot is not a valid way to revoke those aliases. A dedicated
arena is a memory ownership boundary, not an assertion about its bytes.

Make KSM a host opt-in for guest-selected pages. Read-only enforcement
prevents guest-triggered copy-on-write on merged pages; it does not
establish the contents before sealing or eliminate equality, timing, or
cache side channels. In ordinary Linux KSM, disabling KSM on an untrusted
guest's candidate pages is distinct from isolating an enabled guest into
a trust-domain deduplication pool; do not promise the latter.

## Transition

Use an architecture-neutral report format, with a version, bounded count
and fixed-width GPA/length fields. Take a private snapshot of the report
once writers to its source are excluded. Reject overflow, noncanonical
ranges, overlap, zero lengths, alignment mismatches, unowned or exported
units, and reservations that exceed the VM's configured limit before
changing any slot. Define a single protection granularity valid for the
host mappings, KVM, and guest page size; unsupported combinations fail
before enabling the feature.

1. Quiesce all vCPUs and exclude device DMA, backend writes, discard,
   balloon reporting, host mapping aliases, and restore/migration writes.
2. Validate the immutable report against the VMM's actual RAM layout.
3. Apply KVM read-only protection and host read-only protection to every
   selected unit. Verify that no bypass path is left writable.
4. Only after all protections succeed, mark selected units eligible for
   KSM if host policy permits. Resume only after the transition finishes.

A malformed report must not turn on sharing. A failure after applying
any protection is fatal to that VM, not a reason to resume it partially
protected. No unseal or mutable reconfiguration in the first ABI. Snix
is not involved in the report, validation, protection, or KSM policy.

The first implementation gate is a disposable native guest that reports
a known bounded arena, then checks read-only slot and host protections and
nonzero KSM accounting. Also verify that a rejected report changes no KSM
eligibility. Prove device exclusion for the selected arena independently;
the current x86 unsandboxed layout is not evidence of ARM64 parity.
