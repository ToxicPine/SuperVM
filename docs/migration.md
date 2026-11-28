# Prototype migration and rollback

The rebased launcher uses a separate `supervm-v2` shared state tree under
`${XDG_STATE_HOME:-$HOME/.local/state}` and a separate temporary runtime tree.
Do not copy the old Snix database, DAX cache, or metadata index into it.
Prepare again from the original NixOS profile and explicit DAX mode.
Preparation builds a new runner and imports its closure into the new store.
Coverage and index files are regenerated; they are not migration inputs.

The persistent VM directory you pass to the launcher is independent of those
trees. To try an upgrade without modifying the original state:

1. Stop the old VM and ensure no process is writing its image. Back up the
   entire VM state directory, preserving permissions and sparse files.
2. Make a separate copy of that directory for the new launcher. Prepare in
   the copied directory because its absolute path is embedded in the runner.
   Do not reuse the old prepared runner.
3. Boot the copy on x86_64 and verify the writable upper store, profiles,
   application data, and authorized lower-store reads. Retain the original
   image and the old Nix roots until the acceptance checks pass.
4. To roll back, stop the new VM; boot the untouched original directory
   using the old launcher and profile. This does not migrate changes written
   into the new image back to the old one.

In-NAR fsmeta declarations travel with the rebuilt or reingested closure.
Review custom policy against the new build before relying on it. Do not
assume ARM64 can boot x86_64 guest state: the upper store may contain
architecture-specific software. These are operator steps, not a claim of
validated cross-version image compatibility; native upgrade and rollback
tests have not yet been run.
