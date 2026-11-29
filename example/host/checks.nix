{
  flake,
  pkgs,
  system,
}:
let
  host = flake.inputs.nixpkgs.lib.nixosSystem {
    inherit system;
    modules = [
      flake.nixosModules.host
      { system.stateVersion = "24.05"; }
    ];
  };
  cfg = host.config;
  inherit (pkgs) lib;
in
assert cfg.services.supervm.managedStore;
assert cfg.users.users.vmrunner.linger;
assert builtins.elem "kvm" cfg.users.users.vmrunner.extraGroups;
assert lib.hasInfix "vhost-vsock" cfg.services.udev.extraRules;
assert lib.hasInfix "/bin/snix store daemon"
  cfg.systemd.user.services.supervm-store.serviceConfig.ExecStart;
assert lib.hasInfix "supervm metadata -l vsock:2:5000 --whole-store"
  cfg.systemd.user.services.supervm-metadata.serviceConfig.ExecStart;
assert cfg.services.supervm.sharedCidPool;
assert builtins.elem flake.inputs.supervm.packages.${system}.vmm cfg.environment.systemPackages;
assert builtins.elem flake.inputs.supervm.packages.${system}.snix cfg.environment.systemPackages;
pkgs.runCommand "supervm-example-host-check" { } ''
  touch "$out"
''
