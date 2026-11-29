{ nixpkgs, system }:

nixpkgs.lib.nixosSystem {
  inherit system;
  modules = [
    {
      networking.hostName = "supervm";
      system.stateVersion = "24.05";

      users.users.root.password = "";
      services.getty.autologinUser = "root";

      environment.systemPackages = [ ];
    }
  ];
}
