# Host and guest example

- [`host/default.nix`](host/default.nix) configures a NixOS host with crosvm,
  Snix, user services for the shared store and its metadata listener, per-CID
  lock files, and a `vmrunner` user with KVM access. Import `nixosModules.host`
  from this flake into your host configuration; supply the user's login
  credentials locally.
- [`guest/configuration.nix`](guest/configuration.nix) defines the guest.
  `nix build ./example` builds its boot bundle with `dax=always`. That guest
  reads the whole shared store and asks the host for Nix metadata.
  `nix build ./example#isolated` builds the same guest with a database of its
  own closure in the bundle, for
  [serving it nothing else](../README.md#give-a-guest-only-its-own-closure).

Follow the [build, populate, launch steps](../README.md#run-it).
`nix flake check ./example` checks the host configuration and built guest
bundle. It does not boot a VM.

This flake depends on SuperVM through `path:..`. The root project does not
depend on the example. To use it separately, change that input to your SuperVM
checkout or pinned revision.
