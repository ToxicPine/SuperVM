"""Exercise the production relay's stream logic without AF_VSOCK."""
from pathlib import Path
import runpy
import socket
from threading import Thread

module = runpy.run_path(str(Path(__file__).resolve().parents[1] / "guest/metadata-relay.py"))
relay = module["relay"]
port = module["metadata_port"]
assert port("root=tmpfs supervm.metadata_port=5000") == 5000
for cmdline in ("", "supervm.metadata_port=0", "supervm.metadata_port=4294967295",
                "supervm.metadata_port=5 supervm.metadata_port=6"):
    try:
        port(cmdline)
    except ValueError:
        pass
    else:
        raise AssertionError(f"accepted invalid metadata address: {cmdline!r}")

client, relay_client = socket.socketpair()
relay_host, host = socket.socketpair()
with client, relay_client, relay_host, host:
    client.settimeout(2)
    host.settimeout(2)
    worker = Thread(target=relay, args=(relay_client, relay_host), daemon=True)
    worker.start()
    client.sendall(b"request")
    client.shutdown(socket.SHUT_WR)
    assert host.makefile("rb").read() == b"request"
    host.sendall(b"reply")
    host.shutdown(socket.SHUT_WR)
    assert client.makefile("rb").read() == b"reply"
    worker.join(2)
    assert not worker.is_alive()
