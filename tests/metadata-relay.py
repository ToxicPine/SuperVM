"""Exercise the production relay's stream logic without AF_VSOCK."""
from pathlib import Path
import runpy
import socket
from threading import Thread

relay = runpy.run_path(str(Path(__file__).resolve().parents[1] / "nixos/boot/metadata-relay.py"))["relay"]
token = bytes(range(32))

client, relay_client = socket.socketpair()
relay_host, host = socket.socketpair()
with client, relay_client, relay_host, host:
    client.settimeout(2)
    host.settimeout(2)
    worker = Thread(target=relay, args=(relay_client, relay_host, token), daemon=True)
    worker.start()
    client.sendall(b"request")
    client.shutdown(socket.SHUT_WR)
    assert host.makefile("rb").read() == token + b"request"
    host.sendall(b"reply")
    host.shutdown(socket.SHUT_WR)
    assert client.makefile("rb").read() == b"reply"
    worker.join(2)
    assert not worker.is_alive()
