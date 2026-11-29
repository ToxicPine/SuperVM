# Moving from the prototype launcher

This branch no longer exports the shell launcher, its prepared runner, or
its per-guest systemd units. Build a fresh boot bundle from the original
NixOS profile and run the two components directly. See the
[manual setup](manual-metadata.md) for the host-side inputs.

1. Stop the old VM and verify nothing is writing to its state image. Back
   up its state directory, preserving permissions and sparse files.
2. Build the matching architecture and explicit DAX mode. Ingest the
   realized system closure into fresh Snix state. Rebuild indexes and DAX
   backing files; do not carry them over from the old launcher.
3. If the profile's volume layout is unchanged, try a **copy** of the old
   image. First verify writable upper-store data, profiles, application
   state and authorized lower-store reads. Never format the original image.
4. To roll back, stop crosvm and use the untouched original image with the
   old branch. Writes on the copied image do not migrate back automatically.

Review file-sharing policy and signature requirements when reingesting;
in-NAR fsmeta declarations travel with the closure. Do not mix architectures
in a guest's writable upper store. Native upgrade and rollback remain
unvalidated.
