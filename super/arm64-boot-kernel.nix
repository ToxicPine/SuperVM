# Reduced-sharing ARM64 boot profile. It does not use the x86 seal or the
# DAX patches; keep the virtio/overlay root path available before switch-root.
{ lib, linux_latest }:

linux_latest.override {
  kernelPatches = [
    {
      name = "supervm-arm64-seal-fixture";
      patch = ./guest-kernel-patches/0004-arm64-seal-fixture.patch;
    }
  ];
  structuredExtraConfig = with lib.kernel; {
    # Select one development guest granule rather than relying on defconfig.
    ARM64_4K_PAGES = yes;
    BLK_DEV_INITRD = yes;
    DEVTMPFS = yes;

    FUSE_FS = yes;
    VIRTIO_FS = yes;
    VIRTIO_PCI = yes;
    VIRTIO_MMIO = yes;
    VIRTIO_BLK = yes;
    VIRTIO_BALLOON = yes;
    VIRTIO_CONSOLE = yes;
    VSOCKETS = yes;
    VIRTIO_VSOCKETS = yes;
    EXT4_FS = yes;
    OVERLAY_FS = yes;
  };
  ignoreConfigErrors = false;
}
