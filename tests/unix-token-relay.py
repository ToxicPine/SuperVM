#!/usr/bin/env python3
"""Test fixture: prefix Unix socket connections as the guest relay would."""

import pathlib
import socket
import sys
import threading


def pump(source, target):
    try:
        while data := source.recv(65536):
            target.sendall(data)
        target.shutdown(socket.SHUT_WR)
    except OSError:
        # A rejected preface may reset a connection with pending Nix bytes.
        try:
            target.shutdown(socket.SHUT_WR)
        except OSError:
            pass


def relay(client, daemon_socket, token):
    with client, socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as daemon:
        client.settimeout(10)
        daemon.settimeout(10)
        try:
            daemon.connect(daemon_socket)
            daemon.sendall(token)
        except OSError:
            return
        upload = threading.Thread(target=pump, args=(client, daemon))
        upload.start()
        pump(daemon, client)
        upload.join()


def main():
    listen_socket, daemon_socket, token_file = sys.argv[1:]
    token = pathlib.Path(token_file).read_bytes()
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
        listener.bind(listen_socket)
        listener.listen()
        while True:
            client, _ = listener.accept()
            # The smoke test makes one request at a time. Bound concurrency
            # in this fixture rather than approximating the daemon's limits.
            relay(client, daemon_socket, token)


if __name__ == '__main__':
    main()
