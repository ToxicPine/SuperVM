{
  guestKernel,
  python3,
  runCommand,
}:

runCommand "supervm-sealed-x86-kernel" { nativeBuildInputs = [ python3 ]; } ''
  python3 ${./.}/emit.py \
    --vmlinux ${guestKernel.dev}/vmlinux \
    --system-map ${guestKernel}/System.map \
    --config ${guestKernel.configfile} \
    --output "$out"
''
