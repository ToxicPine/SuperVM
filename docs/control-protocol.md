# crosvm and Snix control protocol

Proposed version 1. The current shell launcher and per-VM scoped metadata
listener do not implement the registration and lease contract below.

## Ownership and authorization

crosvm owns one VM, its guest-visible hardware, and the lifetime of its
vCPUs and vsock device. Snix owns the closure store, DAX materialization,
index generations, and both guest store endpoints. NixOS units provision
the control socket, a host-wide CID lock directory, and trusted launch
configuration.

A host operator prepares a versioned manifest containing the VM identity,
trust domain, exact closure roots, sharing policy revision and DAX mode,
and the kernel and range-manifest artifact identities. Snix admits the
manifest under the policy configured for the authenticated host caller.
Snix resolves the closure before admitting the VM and retains its exact
authorized path set. A session uses the same set for Nix metadata and
virtio-fs, including inode-based access and DAX mappings. A shared index
can contain entries outside that set. Its generation, policy and roots
are pinned for the session.

## Control connection

Use one local Unix stream connection per VM instance, opened by crosvm.
The socket lives in a protected host directory. Snix checks the peer's
kernel credentials against its configured launcher identities and applies
their VM and trust-domain permissions. Run mutually untrusted launch
principals under separate host identities. Guest endpoints carry no host
control authority.

Use length-prefixed UTF-8 JSON objects with a 64 KiB frame limit and a
bounded request deadline. Registration is single-use on a connection.
Replies carry an operation name and use stable error codes such as
`unsupported_version`, `denied`, `cid_in_use`, `unknown_artifact`,
`resource_limit`, and `endpoint_failed`.

| Request | Behavior |
| --- | --- |
| `hello { version }` | Select version 1 or fail before allocating resources. |
| `register { manifest_id, cid, instance_id }` | Authorize the manifest, reserve the CID in Snix, pin roots and the index, and start an isolated virtio-fs worker. Return `ready { fs_socket, index_generation, metadata_port, metadata_token }` after both endpoints can serve the session. |
| `release {}` | Withdraw the authority, close guest connections, stop the worker, and drop generation and root leases. Return `released` after teardown. |

crosvm generates a fresh random instance ID on every start. It binds the
configured CID on its own vsock device before registration, and starts
vCPUs only after readiness and successful connection to the returned
filesystem endpoint. Version 1 permits no live root or policy changes.
Connection loss cancels pending registration and revokes an active
session. Snix closes the control connection on worker failure.

### Wire format and session states

Each frame starts with an unsigned 32-bit big-endian byte length, excluding
the prefix. Reject zero and lengths above 65,536 before reading or allocating
the body. The body is one UTF-8 JSON object with an `op` discriminator. For
example, the initial request body is `{"op":"hello","version":1}`. Reject
duplicate or unknown fields, trailing JSON values, and integers outside the
declared type. The hello reply uses the same body as the request. Other
successful replies are `ready` and `released`, with fields as above.
Errors use `{"op":"error","code":"denied"}`; diagnostic text is optional and
must not contain credentials. A malformed frame or unexpected operation
closes the connection rather than attempting stream resynchronization.

| State | Accepted event | Result |
| --- | --- | --- |
| Awaiting hello | Supported hello from an authenticated peer | Awaiting registration |
| Awaiting registration | Authorized register | Starting; reserve CID before starting either endpoint |
| Starting | Both endpoints ready | Active; publish authority and send ready |
| Starting or active | EOF, failed reply write, endpoint failure, or invalid request | Draining; revoke authority and cancel requests |
| Active | Release | Draining; revoke authority and cancel requests |
| Draining | Workers and in-flight storage operations stopped | Drop leases and CID reservation; send released only for explicit release; close |

The client sends requests serially and must not pipeline while waiting for
a reply. The server watches for disconnect during endpoint startup. If
teardown cannot establish that storage users stopped, it must retain
their leases and the CID reservation rather than report successful release.
A single internal registration handle owns these transitions. A later
registration for the same CID never inherits the previous handle.

Bound the time from the first frame byte to the complete request, not just
individual reads; apply a deadline to the initial hello and a separate
deadline to endpoint startup. Do not apply a read-idle timeout to an
active lease: an otherwise idle VM must not lose authority. Release
completion can be timed out by the client without permitting the server
to skip draining.

## Guest metadata authentication

Snix generates a fresh 32-byte random token for each registration. The
VMM supplies the port and token to that instance before boot through
private boot data. Keep the token out of command-line arguments, logs,
prepared artifacts, the shared store, and all KSM-eligible pages. A
root-only guest relay opens vsock and writes the fixed-size token before
forwarding the ordinary Nix daemon byte stream from its local Unix socket.

Snix reads the preface under a short deadline and limits the number of
pending handshakes per CID and globally. It checks the token in constant
time against the active session for the peer CID. The authorization
context and its cancellation signal are captured together before dispatch.
After revocation, a reconnect requires the new session's token. The
token gives authority only to the session's existing read-only store view.

## CID and crash lifecycle

crosvm allocates a CID by taking an exclusive lock on a stable file in
the host-wide allocator directory. All supported launchers use the same
directory and keep the lock files in place. Skip reserved CIDs. If device
binding reports an external collision, release the candidate and try
another. The VMM holds the lock until it has stopped vCPUs, closed its
vsock device and finished Snix teardown. The kernel device reservation
covers launchers outside the cooperative allocator.

Snix binds each active CID to exactly one live registration. On accept,
it captures that registration's instance and authorization context.
Each connection retains that context until closure. It cannot adopt a
later registration for the same CID. The daemon rejects duplicate
registrations while the prior instance is active or draining.

- On VMM exit, control EOF revokes its CID authority and cancels guest
  requests. Snix closes its guest sockets and retains storage leases until
  the worker and reads have drained. The kernel closes the VMM device.
- On daemon exit, every VMM seeing EOF stops the VM. Worker ownership
  must ensure that a dead daemon cannot leave a worker serving a guest.
  A restarted daemon starts with an empty registration table. A live
  old VMM retains its kernel CID reservation until stopped.
- On worker exit, Snix revokes the session and closes its control
  connection. Other sessions retain their own workers and generation
  leases.

For orderly shutdown, stop vCPUs, close the vsock device and send
`release` while still holding the CID lock. Integration tests should cover
an accepted connection and a queued connection attempt across CID reuse.
Both must lose access when the old registration is revoked.

Roots and indexes used by a live session remain pinned through teardown.
Prepared artifacts and administrative roots have independent lifetimes.
Storage recovery must retain uncertain references until outstanding
workers and descriptors are reconciled.

## Shared index access

A worker may use a shared generation only after matching indexed roots
against the snapshot's full path and content identity. Build a bounded
reachability set from the matched roots and check each guest-supplied
inode against it before accessing indexed metadata or mapping file data.
Filter root enumeration by authorized basename as well as reachability.
Several roots can share an inode, so authorizing an inode does not
authorize every name that leads to it. File handles must be bound to the
inode and session that opened them.

Until the index supports these checks, a scoped worker can use the closure
snapshot directly as its root node provider. A requested shared-index
configuration must fail if authorization cannot be established.

The development CLI accepts repeated `--closure-root /nix/store/…` on
both `snix store virtiofs` and `snix nix-daemon`. Both guest endpoints require at least
one root. Virtio-fs applies this scope even with a shared index. The metadata daemon
accepts `--metadata-token-file` on a scoped Unix socket for local tests.
On a native vsock listener, the CLI also requires `--peer-cid` and
checks the accepted peer before reading the token.

The development launcher passes the prepared system closure to both
guest-facing workers. It starts a CID- and token-scoped metadata listener,
waits for the kernel-assigned vsock port, and supplies the credential via
the private initrd before launching crosvm. The guest relay sends the
token on every connection. There is no shared-bridge fallback. Prepare
guests again before launching, and shut down any previous deployment that
still exposes the old shared bridge before testing isolation.

This development path still uses shell ownership and a runtime-local CID reservation.
It does not implement the registration/lease contract or establish
crash-safe CID allocation and revocation described above.

## Local protocol verification

On November 28, 2026, the patched Nix daemon CLI built on Apple Silicon
Darwin. The Unix-socket smoke test with a real Nix client verified that:

- Startup rejected 31- and 33-byte token files.
- A client without a preface timed out, and a client with a wrong token
  was rejected before the Nix handshake.
- A client with the right token queried allowed metadata and retrieved a
  byte-identical NAR. The token did not grant access to another imported
  path, to a same-digest path alias, or to uploads.

```sh
bash tests/scoped-store.sh /path/to/bin/snix
```

The test needs Nix and Python 3.8 or later (`PYTHON` can select the
interpreter). The Python relay is only a local test fixture. This verifies
the token preface and closure scope, not the Linux vsock connection, CID
binding, registration and revocation, or worker isolation.

### Private boot-data fixture

`super/boot/private-initrd.py BASE OUTPUT TOKEN_FILE PORT` writes an
exclusive mode-0600 image for a single launch. It preserves the base
initrd and appends an aligned newc archive containing the root-only
`/supervm-private/metadata` file (four-byte big-endian port followed by
32 token bytes). The launch supervisor must keep the output in a private
runtime directory, outside the Nix store, and remove it on teardown.
The guest initrd must transfer the credential to root-only volatile
storage before switching root. The launcher and guest module use this format. `bash tests/private-initrd.sh` verifies the layout and output
permissions on Darwin, not Linux extraction or guest service startup.

The development launcher now assigns the CID at launch and holds a
nonblocking lock on a stable file in its private runtime directory. This
coordinates launches using that directory. It is not a host-wide
allocator: external or other-user collisions rely on the kernel's device
reservation, and a failed device bind fails that launch. The production
contract above still requires host-wide allocation and managed retry.

The shell launcher applies a Linux parent-death signal to the directly
launched crosvm runner and both per-VM Snix workers. It no longer scans
all host processes for orphaned VMs. The upper-store lock serializes
socket cleanup and is inherited by per-VM workers, not the shared
castore. This does not supervise crosvm descendants as a group or replace
the production control connection. The Linux process test is
`python3 tests/owned-worker.py`; crash/restart and descriptor inheritance
still require Linux validation.

After opening the generated initrd, the launcher unlinks it before
starting crosvm. Only the runner inherits the read descriptor (FD 5);
the shell closes its copy after spawning the runner. The pinned Linux
crosvm initrd loader uses `open_file_or_duplicate` for
`/proc/self/fd/5`. The guest boot test must confirm the descriptor
survives the actual runner/device setup. Re-prepare guests for
the `private-boot-v1` runner contract.

The development launcher now publishes an index on demand after ingestion.
It uses two slots: the published slot and a slot available for rebuilding
only when no filesystem worker holds its shared lock. Publication occurs
after writing both index and coverage. Running workers retain their
selected file and lock; when both slots are occupied, an uncovered
closure cannot launch until a slot is released. This bounds generation
count. Each build also limits individual output files to 256 MiB; this
does not bound the index compiler’s in-memory graph or total castore size. `bash tests/index-generations.sh` exercises
rotation and backpressure with a synthetic index on a host with GNU find
and flock; native worker lock inheritance remains a separate test.

The NixOS host module now optionally provides the managed CID pool:
import `nixosModules.host` and set `services.supervm.sharedCidPool = true`.
Launchers reserve one of 256 stable root-owned files under
`/run/supervm-cids`. When the pool exists, misconfiguration or exhaustion
fails launch rather than falling back. Without it, the prototype explicitly
reports that it is using runtime-local reservations outside the pool range.
This coordinates participating launchers; external device collisions still
fail at KVM/vsock setup, and registration leases and retry are not implemented.
`bash tests/cid-pool.sh` checks lock contention, exhaustion, and reuse.

### Live handshake probe

The `snix nix-daemon` subcommand accepts
`--control-probe-socket PATH --control-probe-uid UID` in place of running
the Nix protocol daemon. Use a new path in an operator-controlled directory.
The probe authenticates the Unix peer, negotiates v1, and replies
`endpoint_failed` to every registration without allocating a CID lease
or starting endpoints. It is not a VM-serving mode.

Run `python3 tests/control-probe.py /path/to/bin/snix` against
the built binary to check negotiation, registration denial, and wrong-UID
disconnect over real Unix sockets. This passed on ARM64 macOS.

Pass a second argument, the built crosvm executable, to also exercise its
`snix-control-probe` subcommand against the same listener. On ARM64 macOS
the crosvm client module compiled in a standalone harness and negotiated v1
with the real Snix process. The full Linux crosvm CLI still needs a build
and run on the target platform.

A metadata index must be a regular file. Snix rejects named pipes without
waiting for a writer and checks the file can be represented as a Rust slice
before mapping it. Index files must remain immutable for the entire mapping
lifetime: never truncate or edit a live inode in place. The regular-file
check does not enforce immutability against another host process.

Patch 0068 applies the prototype's 256 MiB per-index limit to direct Snix
commands as well. Serving rejects an oversized index before mapping or
parsing it; the CLI refuses to publish oversized output. The publication
check does not bound the builder's temporary memory or root traversal.

Patch 0069 rejects oversized fixed sections before serializing them and
checks the exact padded size before allocating the final output buffer.
Traversal state, interned strings, and temporary sections still consume
memory; this is not a total peak-memory budget for index construction.

Patch 0070 charges fixed-format inode and directory-entry costs during
traversal. Once those alone cannot fit in the published index, the builder
stops rather than expanding more directories. This is a lower-bound
format budget, not a bound on backend response size or process RSS.

Patch 0071 also charges unique pooled strings and extended-attribute
entries before appending them to temporary serialization sections.
Repeated values share their existing budget charge. This bounds retained
serialized bytes, not allocator overhead or the earlier graph walk.

Patch 0072 makes offline index preparation available in FUSE-enabled
builds without a virtio-fs backend. On aarch64-darwin, the standalone CLI
ingested a local directory and produced byte-identical indexes on two
builds (`SNIX_STORE=/path/to/snix-store bash tests/offline-index.sh`).
This tests storage composition and index publication, not guest serving.

Index publication now creates a new mode-0600 staging inode exclusively,
syncs the contents, and publishes via rename. On a normal write or rename
error it cleans up its own staging file; after a crash, a stale staging
name is refused rather than reopened. Use a private output directory and
coordinate worker permissions explicitly. This does not fsync the parent
directory or guarantee publication survives a power loss.

Per-session inode visibility now uses a dense bitset over the validated
index's inode domain. For a 256 MiB index and 56-byte records the bitset
payload is at most about 586 KiB per session, before names and temporary
traversal state. This is a format-derived bound for that structure, not
a measured worker memory reduction.

A direct `snix store virtiofs` worker can select repeatable
`--dax-allow-digest` and `--dax-deny-digest` overrides for stock blobs.
Arguments use Snix's `blake3-BASE64` digest representation, not the
hexadecimal cache filename. When exposed, read the value from
`user.snix.castore.blob.digest`. Overrides are per worker and fixed for its
lifetime. Denial wins over explicit allowance, in-NAR hints, and
`--dax-allow-unmarked`. Allowance changes only DAX eligibility; it does
not make an unauthorized path or inode visible. In whole-store mode a
denied mapping can fail rather than be transparently read in buffered
mode. No claim about cache side-channel isolation follows from this policy.

At debug log level, an authorized inode's DAX setup request records the
effective rule: explicit denial, explicit allowance, in-NAR declaration,
whole-store mode, or unmarked. This explains DAX policy only. Passing it
does not establish alignment, backing-file availability, or successful
vhost-user mapping.

Store the same overrides in a versioned operator file with
`snix store virtiofs --dax-policy-file PATH --dax-backing-dir DIR ...`.
Version 1 is JSON: `{"version":1,"allow":[],"deny":[]}`. Both arrays are
optional and contain `blake3-BASE64` strings. A worker loads the file once
at startup, unions it with explicit digest flags, and fails startup on
unknown fields, unsupported versions, invalid digests, or input above
64 KiB. Denials still win across file and CLI. Keep the file and its
parent directory under host operator control; use a new worker to change
policy, not an in-place update to a running session.

Use `snix store dax-policy-explain DIGEST --dax-policy-file PATH` to
evaluate the same configuration offline. Pass `--marked` to model an
in-NAR hint; add the same digest or whole-store flags as the worker.
The answer is conditional on those inputs: it does not look up the
file, verify a declaration, authorize an inode, or attempt a mapping.

Use `--dax-cache-domain NAME` with `--dax-backing-dir ROOT` to keep
content-addressed materializations and cache locks separate by host-chosen
domain. Workers in the same domain use `ROOT/domain-NAME` and can reuse
backing inodes. Give that resolved directory to `dax-cache-prune`. Names
are 1–64 lowercase ASCII letters, digits, dashes, or underscores.
The root must be private to trusted host operators; the domain setting
does not sandbox a worker, partition the authoritative store, or affect
KSM. Omitting it uses the backing directory directly.

`--dax-max-blob-bytes BYTES` sets a per-worker upper bound on the size of
any blob it can map through DAX. Per-inode mode does not advertise DAX for
larger files; a forced mapping for such a file fails before opening or
materializing its backing file, even on a cache hit. This applies to the
full blob, not the requested extent. It is opt-in and does not bound
total cache growth, for which operators still need a separate budget.

`--dax-cache-max-bytes BYTES` optionally caps published logical bytes in a
DAX cache directory. Configure the same cap on **every** writer for that
directory, and stop old writers before enabling it. On a miss, a
cross-process lock covers inventory, materialization, and publication.
A miss can fail with storage-full or lock contention; cache hits do not
scan the directory. This conservative implementation serializes cold
misses and scans published entries on each miss. It does not evict,
account for staging leftovers or disk block overhead, or constrain
writers that ignore the cap. Use a filesystem quota as well where a hard
physical disk limit is required. Native throughput remains unmeasured.

Pass `--control-probe-registry PATH` to exercise manifest admission over
an authenticated socket. The host-provisioned file is a JSON array of
`{"id":"prepared","manifest":{...}}` entries using the manifest v1 fields
above. It is loaded once before binding, with a 1 MiB limit and unique
nonempty IDs. With a registry, unknown or other-UID manifests return
`unknown_artifact`, invalid admission returns `denied`, and admitted
manifests still return `endpoint_failed`. The probe allocates no leases
and does not start guest-facing endpoints.

The control listener refuses to overwrite an existing socket path. On
orderly shutdown it removes its own bound path if it still names the
same socket inode. This relies on the operator-owned directory; it is not
a substitute for directory permissions or cleanup after SIGKILL.

Registry IDs and registration manifest/instance IDs are opaque ASCII
identifiers of up to 128 bytes. Start with a letter or digit; subsequent
characters may also include dots, dashes, and underscores. The wire parser
rejects reserved CIDs 0–2 and 4294967295 before admission. These checks do
not allocate a CID or authenticate an instance by themselves.

The standalone Nix guest listener owns its client tasks in a bounded join
set. It accepts at most 64 active tasks and drops the set with the listener,
aborting outstanding requests rather than detaching their authorization
context. This is not a graceful drain of storage jobs spawned outside that
set, nor a complete production registration teardown.

The Nix listener now handles orderly shutdown by closing admission,
cancelling all client tasks, and joining them before giving up its
storage context. The CLI allows up to two seconds for this path, then
reports a shutdown timeout. This does not guarantee drainage of
independent storage jobs or cover abrupt process termination.

Both Snix virtio-fs entry points pass the advertised DAX window into
the filesystem request handler. Setup requests outside that window
are rejected before opening or materializing a blob. Unmap batches are
checked in full before forwarding any operation. This checks host-page
alignment and window overflow; it does not establish guest page-size
compatibility or replace the VMM's independent mapping checks.

A standalone virtio-fs worker requires a fresh socket pathname: startup
does not unlink an existing file or another listener. Use a private
per-session directory and remove stale paths only after verifying the
previous worker is gone. The native component gate checks that an
occupied endpoint path is preserved and does not publish readiness.

Standalone crosvm can opt into the operator-provisioned host pool with
`--vsock 1024 --vsock-cid-pool /run/supervm-cids`. All cooperating
launchers must use the same stable files in a directory they cannot
modify. crosvm opens the existing CID file without following a symlink
and holds an exclusive, nonblocking lock through VM execution. An
absent or busy entry fails startup. This is explicit CID selection,
not a pool search, and the lock is not guest authorization or a Snix
lease. Do not simultaneously pre-lock the same entry in a launcher.

The native component smoke test exercises the packaged crosvm command
against absent, symlinked, reserved, and externally locked CID entries.
It checks that a failed contender leaves the existing lock untouched.
This test runs before KVM setup and does not exercise Snix registration.

### Lifecycle fixture validation

The Snix CLI test suite drives the registration lifecycle over a Unix
socket pair with controlled readiness, worker-exit, and drain events.
It checks that EOF and daemon shutdown cancel a partial startup; an active
worker exit closes the control stream before draining; and a release is
acknowledged only after successful drain. A failed drain closes without
acknowledging release and leaves the CID unavailable for reuse. Endpoint
ownership remains with the caller on drain failure so storage references
can be retained until reconciled.

Run the fixture suite from the repository root on Apple Silicon:

```sh
nix build --no-link --impure --expr \
  '((builtins.getFlake ("path:" + toString ./flakes/snix)).lib.depotFor "aarch64-darwin").snix.cli.nix-daemon'
```

The fixture does not launch real guest endpoints and is not built into the
release CLI. The live control probe still allocates no leases and never
returns `ready`. The next integration step is a supervisor for the real
per-VM endpoints that retains storage leases and can prove worker teardown;
only then can the probe's unconditional failure be replaced by admission.

The standalone metadata command now uses the same two-stage endpoint prepared
for registration. Binding owns the socket and can report its kernel-assigned
vsock port, but has no store handle and cannot negotiate with queued peers.
Activation consumes that socket and requires a `ReadOnlyDaemon` backed by a
closure snapshot. On stop or listener failure, it closes admission and joins
its connection tasks. This does not drain independent storage work or activate
any production registration by itself. A Unix-socket test checks that staged
peers receive no handshake and are disconnected if startup drops the socket.

The virtio-fs worker now also separates preparation from frontend negotiation.
Preparation initializes the backend and binds its private socket; it returns a
single-use owner that either starts negotiation or is dropped to cancel startup.
The worker supervisor is responsible for removing its session-owned pathname.
This split does not sandbox the worker or enforce a registration lease by
itself; the standalone command still prepares and serves in one invocation.

`snix store virtiofs --supervised --ready-file PATH` stages the worker
behind an inherited stdin pipe. The worker publishes readiness and then
waits for a single `0x01` activation byte before it negotiates with the
VMM. The supervisor must keep the pipe's only write end open, never pass
it to another process, and reap the worker before releasing the registration.
EOF or invalid input terminates the worker, including after activation;
this is a liveness mechanism for a cooperating process, not isolation from
an untrusted worker or proof of descendant teardown. Standalone use does
not opt into the pipe and keeps its existing behavior.

The supervisor-side `SupervisedChild` API owns the child and the exclusive
pipe write end together. It sends one activation byte after the caller
confirms readiness. To drain, it closes the pipe, waits for a bounded grace
period, then force-stops if needed and waits for reaping. Cancelling an exit
wait does not drop the child or pipe. A successful drain is evidence only
for the direct child; a registration still needs worker isolation and a
separate accounting of storage users and descriptors.

In the registration fixture, preparing endpoints and activating them are
distinct steps. The CID is reserved during preparation and marked active
before the activation call. The wire `ready` reply is sent only after
activation succeeds; failure drains the prepared endpoints before replying
`endpoint_failed`. This ordering is tested, but the live probe still does
not activate guest endpoints.
