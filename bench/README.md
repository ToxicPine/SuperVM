# Fleet memory benchmark

Boots a number of idle guests and reports the host memory that they and their
host services use, with every shared page counted once.

## Run it

The host needs what the [top-level README](../README.md#run-it) asks for, a
systemd user session, and cgroup v2. The two families that share kernel text
also need the host's KSM scanner running. The benchmark changes no host setting,
so start the scanner yourself:

```sh
echo 1 | sudo tee /sys/kernel/mm/ksm/run
```

Then, from the checkout:

```sh
nix run ./bench -- 32 > result.json
```

This runs 32 guests in each family, one family after another. The first run
builds the guest, which compiles the guest kernel unless the example already
did. With more than one guest, a family takes at least four minutes, because
memory has to hold still before each of its two readings.

| Option                  | Default                  | Meaning                                                    |
| ----------------------- | ------------------------ | ---------------------------------------------------------- |
| `GUESTS`                | required                 | Guests in each family.                                     |
| `--family NAME`         | all four                 | Run only this family. Repeatable.                          |
| `--guest-ram-mib N`     | 512                      | The most RAM a guest can use. See [guest RAM](#guest-ram). |
| `--no-page-reporting`   | reporting on             | Guests keep the memory they free, and so does the host.    |
| `--host-reserve-mib N`  | 2048                     | Stop adding guests before the host has less available.     |
| `--settle-interval SEC` | 30                       | Seconds between the readings that decide memory is still.  |
| `--store-dir DIR`       | `~/.cache/supervm-bench` | The benchmark's own Snix store, kept between runs.         |

`nix run` supplies the remaining options: `--modified-crosvm`, `--stock-crosvm`,
`--snix`, one `--bundle FAMILY=PATH` per family, and `--metadata-port`. To
benchmark other builds, run the script yourself in a cgroup of its own:

```sh
systemd-run --user --scope -p Delegate=yes -- ./bench/bench.py 32 \
  --modified-crosvm PATH --snix PATH --bundle shared=PATH --family shared
```

## Families

Each family is the same [minimal NixOS guest](guest.nix) on the same guest
kernel. The first three are launched as the top-level README launches a guest.

| Family     | Store files                      | Kernel text          | Guest can read       |
| ---------- | -------------------------------- | -------------------- | -------------------- |
| `shared`   | mapped from one host cache       | sealed and merged    | the whole store      |
| `isolated` | mapped from one host cache       | sealed and merged    | its own closure only |
| `unshared` | read into each guest's own cache | sealed, never merged | the whole store      |
| `stock`    | read from a disk image           | not sealed           | its own closure only |

`shared` and `unshared` guests ask one metadata endpoint about store paths.
`isolated` guests carry their own path database and have no vsock device.

`stock` is the baseline: [crosvm without the patches](flake.nix), no Snix
process, and each guest's store on a read-only
[image of its closure](stock.nix).

## Result

Standard output receives one JSON object, with one member per family that was
measured:

```json
{
  "shared": {
    "guests": 32,
    "total_bytes": 0,
    "one_guest_bytes": 0,
    "bytes_per_extra_guest": 0,
    "settled": true,
    "first_boot_seconds": 0.0,
    "cgroup_bytes": { "anon": 0, "shmem": 0, "file": 0, "kernel": 0 },
    "ksm_merged_bytes": 0,
    "processes": [
      { "role": "vmm", "backing": "guest_ram", "count": 32, "pss_bytes": 0 }
    ]
  }
}
```

| Field                   | Meaning                                                                                           |
| ----------------------- | ------------------------------------------------------------------------------------------------- |
| `guests`                | Guests running when the family was measured.                                                      |
| `total_bytes`           | Memory of the family's cgroup with all guests running, once settled.                              |
| `one_guest_bytes`       | The same reading with only the first guest running.                                               |
| `bytes_per_extra_guest` | `(total_bytes - one_guest_bytes) / (guests - 1)`. `null` with one guest.                          |
| `settled`               | Whether both readings settled within ten minutes.                                                 |
| `first_boot_seconds`    | From starting the first guest's VMM to its login prompt on the serial console.                    |
| `cgroup_bytes`          | The kernel's breakdown of `total_bytes`. `file` includes `shmem`.                                 |
| `ksm_merged_bytes`      | Memory the family's processes map from pages KSM merged. `null` if the kernel does not report it. |
| `processes`             | Proportional memory (PSS) of the family's processes, by role and by what backs it.                |

A page that KSM merged between four guests counts four times in
`ksm_merged_bytes`, once per guest that maps it.

`role` is `vmm`, `file_endpoint`, `metadata_endpoint` or `store_daemon`.
`backing` splits a VMM's memory into `guest_ram`, `sealed_kernel_text`,
`shared_file_cache` and `vmm_own`, and a file endpoint's into `guest_ram` and
`file_endpoint_own`. Every other role has the single backing `all`.

PSS divides a shared page among the processes that map it, so merged kernel text
and shared files shrink per guest as guests are added. A file endpoint maps its
guest's RAM to serve requests, so the guest RAM it has touched is divided
between it and the VMM. A guest's RAM is the sum of both `guest_ram` entries.

## Failures

Standard error stays empty unless something fails. Each failure is one JSON
object on its own line, and the exit status is then 1:

```text
{"error": "process_exited", "family": "shared", "role": "vmm", "status": 1, "log": "/tmp/supervm-bench.k3x/shared/guest-1.serial.log"}
```

| `error`                       | Meaning                                                                    |
| ----------------------------- | -------------------------------------------------------------------------- |
| `cgroup_not_delegated`        | The script was not started in a cgroup of its own. Use `systemd-run`.      |
| `device_inaccessible`         | No read-write access to `path`.                                            |
| `ksm_stopped`                 | The KSM scanner is off and a chosen family merges kernel text.             |
| `tool_missing`                | `nix` or `mkfs.ext4` is not on `PATH`.                                     |
| `not_executable`              | `path`, given as a crosvm or as `--snix`, is not a program.                |
| `crosvm_missing`              | A chosen family needs the crosvm that `option` names.                      |
| `bundle_missing`              | No `--bundle` for a chosen family.                                         |
| `bundle_invalid`              | `path` is not a boot bundle.                                               |
| `command_failed`              | `command` exited with `status`.                                            |
| `process_exited`              | A VMM or host service exited with `status` while it was needed.            |
| `timed_out`                   | A process was not ready, or a cgroup did not change state, in time.        |
| `no_free_vsock_cid`           | Every CID the benchmark tried is locked by another launcher.               |
| `os_error`                    | A system call failed with `errno` on `path`.                               |
| `host_memory_reserve_reached` | The family stopped at `guests` to keep the host reserve. It was measured.  |
| `memory_unsettled`            | Memory was still moving after ten minutes. The family was measured anyway. |

Process logs are written under `/tmp/supervm-bench.*`. A run without failures
deletes them. A run with failures keeps them, and the failure names the log to
read. An invalid command line is reported by the argument parser, as text, with
exit status 2.

## Method

Everything a family needs on the host runs in one cgroup: a store daemon, the
metadata endpoint if the family has one, and each guest's file endpoint and VMM.
The guest is imported into the benchmark's store before the cgroup has any
process in it, so importing is not measured.

1. Boot one guest and wait for its login prompt.
2. Wait for memory to settle, and read it. This is `one_guest_bytes`.
3. Boot the remaining guests in batches, then settle and read again. This is
   `total_bytes`.
4. Freeze the cgroup, read every process's `smaps`, and thaw it.
5. Kill the cgroup and delete the family's file cache.

A reading is the median of five samples of the cgroup's `memory.current`, one
second apart. Memory has settled when three readings in a row,
`--settle-interval` apart, differ from the one before by less than 1%. For the
families that merge kernel text, the host's count of merged pages must hold as
still, because a merge in progress is too small to move the total by 1%.

## Reading the numbers

**The total includes memory the host could reclaim.** `cgroup_bytes.file` minus
`cgroup_bytes.shmem` is page cache, mostly store files the store daemon read.
`shmem` is guest RAM and the shared file cache, which the host cannot drop.

**`bytes_per_extra_guest` needs a large fleet.** `one_guest_bytes` contains
everything that exists once: the store daemon, the metadata endpoint and the
shared file cache. The store daemon's memory moves by hundreds of MiB as it
serves guests, and with a few guests that movement outweighs the guests
themselves. Two example guests measured on the test host gave a negative value,
because the store daemon held less with two guests running than it had with one.
`processes` shows where the memory is whatever the fleet size.

### Guest RAM

`--guest-ram-mib` is a ceiling, not an allocation. The host backs a page of
guest RAM when the guest first touches it, so an idle guest costs the host less
than its RAM size. A guest returns the pages it frees and the host releases
them, as in the top-level README's recipe. With `--no-page-reporting` the host
keeps whatever it has backed.

A SuperVM VMM maps guest RAM afresh when it seals the kernel text. Its
`guest_ram` then counts only the pages the guest has touched since, about 20 MiB
fewer per guest than the host holds. `cgroup_bytes.shmem` counts them all.

## Checking the script

```sh
RUFF_NO_CACHE=true nix shell nixpkgs#ruff nixpkgs#ty -c \
  sh -c 'cd bench && ruff format --check . && ruff check . && ty check'
```
