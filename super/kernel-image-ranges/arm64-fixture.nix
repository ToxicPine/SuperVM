{
  lib,
  stdenv,
  binutils,
  cpio,
  pkgsStatic,
  python3,
  runCommand,
  guestKernel,
}:

assert stdenv.hostPlatform.system == "aarch64-linux";
runCommand "supervm-arm64-seal-fixture"
  {
    nativeBuildInputs = [ binutils cpio python3 ];
    passthru.guestKernel = guestKernel;
  }
  ''
    mkdir -p "$out"
    ln -s ${guestKernel.out}/Image "$out/kernel"
    python3 ${./arm64-fixture-map.py} "$out/kernel" ${guestKernel.dev}/vmlinux \
      --nm ${lib.getBin binutils}/bin/nm --payload-base 0x80000000 > "$out/private-map.json"
    # The fixture reaches kernel_init without accessing a filesystem service.
    mkdir -p initramfs/bin initramfs/dev
    cp ${pkgsStatic.busybox}/bin/busybox initramfs/bin/busybox
    cat > initramfs/init <<'INIT'
    #!/bin/busybox sh
    # With an initramfs the kernel does not automatically mount devtmpfs.
    /bin/busybox mount -t devtmpfs devtmpfs /dev || exit 1
    printf '%s\n' 'SuperVM ARM64 fixture entered userspace' > /dev/console || exit 1
    while true; do /bin/busybox sleep 60; done
    INIT
    chmod 0755 initramfs/init
    (
      cd initramfs
      touch -d @0 . bin bin/busybox dev init
      printf '%s\n' . bin bin/busybox dev init | cpio --quiet --reproducible --owner 0:0 -o -H newc
    ) > "$out/initrd"
  ''
