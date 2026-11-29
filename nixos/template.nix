# The template SuperVM merges over a caller's NixOS configuration.
#
# A caller brings a plain NixOS configuration and does not have to know about
# microvm.nix, Snix or DAX; this is what turns one into a SuperVM guest. Kept
# here rather than in the wrapper script so the policy it encodes is
# reviewable as Nix and can be evaluated on its own.

{
  microvm,
  overlayStoreModule,
}:

{
  # Architecture-specific boot kernel.
  guestKernel,

  # DAX policy selected when building the guest.
  daxMode,
}:

[
  microvm.nixosModules.microvm
  overlayStoreModule
  (
    { lib, ... }:
    {
      options.supervm.stateVolumeMiB = lib.mkOption {
        type = lib.types.ints.positive;
        default = 4096;
        description = "Capacity in MiB when creating a new private state image. Existing images are not resized.";
      };
    }
  )
  (
    {
      config,
      pkgs,
      lib,
      ...
    }:
    {
      supervm = {
        enable = true;

        # The direct host command supplies the real backend endpoint.
        lowerStoreFsSocket = "/unused-supervm-fs.sock";

        dax = {
          mode = daxMode;
          window = null;
        };
      };

      # Do not let a caller replace the selected boot kernel implicitly.
      boot = {
        kernelPackages = lib.mkForce (pkgs.linuxPackagesFor guestKernel);
        # NixOS applies these modifiers after `kernelPackages`; force them empty
        # so the range artifact and the kernel actually booted remain identical.
        kernelPatches = lib.mkForce [ ];
        kernel.features = lib.mkForce { };
        kernel.randstructSeed = lib.mkForce "";
      };

      # The virtual hardware is fixed and its drivers are built into the guest
      # kernel, so the stock initrd module set (SATA, USB, keyboards, LVM) is
      # dead weight that is unpacked into guest RAM on every boot. The same
      # goes for microvm.nix's own list: virtio, virtio-fs and overlayfs are
      # built in, and 9p is not used. A module loaded at boot costs every guest
      # its own copy of the text in vmalloc, where built-in text is shared
      # through the kernel image ranges; dropping these took a guest from
      # 13.7 MiB to 4.7 MiB of vmalloc. Callers needing initrd modules of
      # their own still have `boot.initrd.availableKernelModules`.
      boot.initrd.includeDefaultModules = lib.mkDefault false;
      boot.initrd.kernelModules = lib.mkForce [ ];

      # A microVM has no radio. cfg80211 (with rfkill in tow) is autoloaded
      # regardless and is the largest module an idle guest carried.
      boot.blacklistedKernelModules = [ "cfg80211" ];

      # Free page reporting only returns free blocks of at least this order to
      # the host. The default, the 2 MiB pageblock, leaves every smaller free
      # fragment resident on the host: about 15 MiB on an idle 512 MiB guest,
      # since post-boot free memory is fragmented. Order 0 reports everything;
      # reporting is batched and delayed, so an idle guest pays nothing for it.
      boot.kernelParams = [ "page_reporting.page_reporting_order=0" ];

      microvm = {
        hypervisor = "crosvm";
        # Free page reporting is what lets a guest's freed memory leave the
        # host; a balloon device alone only lets the host take memory back by
        # asking. Reporting is on by default for the same reason DAX is: a
        # guest that keeps every page it ever touched defeats the point.
        balloon = true;
        # Set the guest's vsock transport up; the actual CID is selected by crosvm.
        vsock.cid = 2147483647;

        # The overlay's upper layer, on a real filesystem. OverlayFS needs an
        # upper supporting trusted.*/user.* xattrs and valid d_type, which
        # rules out handing it over virtio-fs. This image name is only
        # an input to microvm.nix's guest-volume configuration.
        volumes = [
          {
            image = "state.img";
            mountPoint = config.supervm.dataDir;
            size = config.supervm.stateVolumeMiB;
          }
        ];
      };
    }
  )
]
