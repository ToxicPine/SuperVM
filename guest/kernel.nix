# Guest kernel able to mount virtio-fs with `-o dax`, and to have its core
# text sealed and shared once it has booted.
#
# CONFIG_FUSE_DAX depends on CONFIG_FS_DAX, which nixpkgs ships unset, so no
# stock kernel can do this. FS_DAX itself needs only MMU and ZONE_DEVICE, both
# already enabled, so turning it on is enough.
#
# Core text is writable and unmerged during initialization. The patched kernel
# reports it to the VMM for a one-way seal before userspace; only sealed pages
# may be merged. x86 static-call trampolines stay writable and unreported, and
# every other way of patching core text is configured out below.
#
# Worth checking the built config rather than assuming: where DAX is
# unavailable the guest falls back to ordinary reads instead of failing, so a
# missing option is invisible at boot.

{
  lib,
  linux_latest,
  system,
}:

let
  isX86 = system == "x86_64-linux";
  isArm64 = system == "aarch64-linux";
in
assert isX86 || isArm64;
linux_latest.override {
  kernelPatches = [
    {
      name = "fuse-dax-configurable-range-size";
      patch = ./patches/0001-fuse-dax-make-the-mapping-range-size-configurable.patch;
    }
    {
      name = "virtiofs-dynamic-dax-memmap";
      patch = ./patches/0002-virtiofs-populate-DAX-memmap-on-demand.patch;
    }
    {
      name = "supervm-direct-boot-sealing";
      patch = ./patches/0003-supervm-direct-boot-sealing.patch;
    }
  ];

  structuredExtraConfig =
    with lib.kernel;
    {
      # VIRTIO_FS cannot be `y` while FUSE_FS is `m`; kconfig re-asks and the
      # generator aborts on the repeated question. Building both in also means
      # the guest can mount virtio-fs without loading modules.
      FUSE_FS = yes;
      VIRTIO_FS = yes;

      FS_DAX = yes;
      FUSE_DAX = yes;

      # The DAX window is handed out in ranges of this size, one range per file
      # at minimum. A store closure is mostly small files, so 2 MiB ranges need
      # a window many times the mapped data. 64 KiB ranges pack small files
      # into fewer live memmap chunks. Unused chunks carry no struct pages;
      # the dynamic-memmap patch releases them when their last range is freed.
      FUSE_DAX_SHIFT = freeform "16";

      # The block driver scans partitions during probe and must run after the
      # seal. The example initrd loads it before mounting the state volume.
      VIRTIO_PCI = yes;
      VIRTIO_MMIO = yes;
      VIRTIO_BLK = module;
      VIRTIO_BALLOON = yes;
      VIRTIO_CONSOLE = yes;
      VSOCKETS = yes;
      VIRTIO_VSOCKETS = yes;
      EXT4_FS = yes;
      OVERLAY_FS = yes;

      # Keep runtime text patching out of the ranges sealed after init.
      STRICT_KERNEL_RWX = yes;
      STRICT_MODULE_RWX = yes;
      DEBUG_WX = yes;

      SUPERVM_BOOT_SEAL = yes;
      JUMP_LABEL = lib.mkForce unset;
      KGDB = lib.mkForce no;
      FTRACE = lib.mkForce no;
      KPROBES = lib.mkForce no;
      BPF_JIT = lib.mkForce no;

      BPF_EVENTS = lib.mkForce unset;
      BPF_JIT_ALWAYS_ON = lib.mkForce unset;
      BPF_LSM = lib.mkForce unset;
      FTRACE_SYSCALLS = lib.mkForce unset;
      FUNCTION_GRAPH_RETVAL = lib.mkForce unset;
      FUNCTION_PROFILER = lib.mkForce unset;
      FUNCTION_TRACER = lib.mkForce unset;
      HID_BPF = lib.mkForce unset;
      NET_SCH_BPF = lib.mkForce unset;
      NET_DROP_MONITOR = lib.mkForce unset;
      RING_BUFFER_BENCHMARK = lib.mkForce unset;
      SCHED_CLASS_EXT = lib.mkForce unset;
      SCHED_TRACER = lib.mkForce unset;
      STACK_TRACER = lib.mkForce unset;
      UPROBE_EVENTS = lib.mkForce unset;

      # LIVEPATCH is not visible once its tracing dependencies are gone. Disable
      # both kexec entry points and crash-kernel support as well.
      CRASH_DUMP = lib.mkForce unset;
      KEXEC = lib.mkForce no;
      KEXEC_FILE = lib.mkForce no;
      KEXEC_HANDOVER = lib.mkForce no;
      KEXEC_JUMP = lib.mkForce unset;
      LIVEUPDATE = lib.mkForce unset;
      PROC_VMCORE = lib.mkForce unset;
      HIBERNATION = lib.mkForce no;

      # Block-layer integrity metadata reserves 4 MiB at boot for devices that
      # carry T10 protection information, which a guest's virtio disks do not.
      # The other options select it.
      BLK_DEV_INTEGRITY = lib.mkForce no;
      DM_INTEGRITY = lib.mkForce no;
      TCM_IBLOCK = lib.mkForce no;
    }
    // lib.optionalAttrs isArm64 {
      SCSI_HISI_SAS = lib.mkForce no;
      ARM64_4K_PAGES = yes;
      BLK_DEV_INITRD = yes;
      DEVTMPFS = yes;
      KVM = lib.mkForce no;
      KVM_GENERIC_DIRTYLOG_READ_PROTECT = lib.mkForce unset;
      KVM_MMIO = lib.mkForce unset;
      KVM_VFIO = lib.mkForce unset;
    }
    // lib.optionalAttrs isX86 {
      # The x86 direct ELF boot path uses linked physical addresses.
      RANDOMIZE_BASE = lib.mkForce no;
      # retbleed=stuff uses lazily generated core call thunks.
      MITIGATION_CALL_DEPTH_TRACKING = lib.mkForce no;
    };

  ignoreConfigErrors = false;
}
