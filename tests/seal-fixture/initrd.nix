{
  cpio,
  pkgsStatic,
  runCommand,
}:

runCommand "supervm-seal-fixture-initrd" { nativeBuildInputs = [ cpio ]; } ''
  mkdir -p root/bin root/dev
  cp ${pkgsStatic.busybox}/bin/busybox root/bin/busybox
  cat > root/init <<'INIT'
  #!/bin/busybox sh
  /bin/busybox mount -t devtmpfs devtmpfs /dev || exit 1
  printf '%s\n' 'SuperVM seal fixture entered userspace' > /dev/console || exit 1
  while true; do /bin/busybox sleep 60; done
  INIT
  chmod 0755 root/init
  (
    cd root
    touch -d @0 . bin bin/busybox dev init
    printf '%s\n' . bin bin/busybox dev init | cpio --quiet --reproducible --owner 0:0 -o -H newc
  ) > "$out"
''
