# Frees the memory that holds the initrd's files once the system has booted.
#
# The guest kernel mounts the initramfs on top of an immutable root, so systemd
# can pivot out of it and unmount it, and then leaves its files alone on the
# assumption that the unmount released them. The filesystem outlives the
# unmount, and with it every file of the initrd: about 70 MiB of each guest's
# RAM, which the guest can neither reclaim nor return to the host.
#
# The initrd therefore keeps a second mount of its root below /run, which the
# switch to the real root carries over, and the booted system empties it.
# Requires `boot.initrd.systemd.enable`.

{ pkgs, ... }:

let
  initramfs = "/run/initramfs-root";
in
{
  boot.initrd.systemd.mounts = [
    {
      what = "/";
      where = initramfs;
      options = "bind";
      wantedBy = [ "initrd-switch-root.target" ];
      before = [ "initrd-switch-root.service" ];
      unitConfig.DefaultDependencies = false;
    }
  ];

  systemd.services.free-initramfs = {
    description = "Free the initramfs";
    wantedBy = [ "sysinit.target" ];
    unitConfig = {
      DefaultDependencies = false;
      ConditionPathIsMountPoint = initramfs;
    };
    serviceConfig = {
      Type = "oneshot";
      # The mount is not recursive: it shows the initramfs alone, and nothing
      # that was mounted in it.
      ExecStart = "${pkgs.findutils}/bin/find ${initramfs} -xdev -mindepth 1 -delete";
      ExecStartPost = "${pkgs.util-linux}/bin/umount ${initramfs}";
    };
  };
}
