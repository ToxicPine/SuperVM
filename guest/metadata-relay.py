#!/usr/bin/env python3
"""Forward one systemd-accepted Nix connection to the scoped host listener."""

import socket
from pathlib import Path
from threading import Thread


def metadata_port(cmdline):
    prefix = "supervm.metadata_port="
    values = [word.removeprefix(prefix) for word in cmdline.split() if word.startswith(prefix)]
    if len(values) != 1 or not values[0].isascii() or not values[0].isdecimal():
        raise ValueError("expected one SuperVM metadata port")
    port = int(values[0])
    if not 1 <= port < 2**32 - 1:
        raise ValueError("invalid SuperVM metadata port")
    return port


def relay(client, host):
    host.settimeout(None)

    def copy(source, target):
        try:
            while data := source.recv(65536):
                target.sendall(data)
            target.shutdown(socket.SHUT_WR)
        except OSError:
            # A transport error must wake the other direction as well.
            for stream in (source, target):
                try:
                    stream.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass

    upload = Thread(target=copy, args=(client, host))
    upload.start()
    copy(host, client)
    upload.join()


def main():
    port = metadata_port(Path("/proc/cmdline").read_text())
    with socket.socket(fileno=0) as client:
        with socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM) as host:
            host.settimeout(5)
            host.connect((socket.VMADDR_CID_HOST, port))
            relay(client, host)


if __name__ == "__main__":
    main()
