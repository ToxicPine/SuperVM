#!/usr/bin/env python3
"""Forward one systemd-accepted Nix connection to the scoped host listener."""

import socket
import sys
from threading import Thread


def read_credential(path):
    with open(path, "rb") as source:
        data = source.read(37)
    if len(data) != 36:
        raise ValueError("invalid metadata credential length")
    port = int.from_bytes(data[:4], "big")
    if not 1 <= port < 2**32 - 1:
        raise ValueError("invalid metadata port")
    return port, data[4:]


def relay(client, host, token):
    host.sendall(token)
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
    port, token = read_credential(sys.argv[1])
    with socket.socket(fileno=0) as client:
        with socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM) as host:
            host.settimeout(5)
            host.connect((socket.VMADDR_CID_HOST, port))
            relay(client, host, token)


if __name__ == "__main__":
    main()
