"""Real CLI journeys from closure ingestion to guest access and reclamation."""

from __future__ import annotations

from collections.abc import Iterator
from contextlib import contextmanager
from dataclasses import dataclass
import json
import os
from pathlib import Path
import secrets
import shutil
import socket
import struct
import tempfile
from typing import cast

from lib.harness import Journey, require

# Nix's native JSON-format-1 graph, including signatures and integer NAR sizes.
type Json = None | bool | int | float | str | list[Json] | dict[str, Json]


def graph_entries(data: bytes) -> tuple[Json, list[dict[str, Json]]]:
    graph = cast(Json, json.loads(data))
    values = list(graph.values()) if isinstance(graph, dict) else graph
    require(isinstance(values, list), "Nix returned an invalid reference graph")
    assert isinstance(values, list)
    entries: list[dict[str, Json]] = []
    for value in values:
        require(isinstance(value, dict), "Nix returned an invalid path-info entry")
        assert isinstance(value, dict)
        entries.append(value)
    require(bool(entries), "Nix returned an empty graph")
    return graph, entries


@dataclass
class Store:
    test: Journey
    binary: Path
    work: Path
    env: dict[str, str]

    def command(self, *args: str | Path) -> list[str | Path]:
        return [self.binary, "store", *args]

    def run(self, *args: str | Path, data: bytes | None = None, error: str | None = None) -> bytes:
        return self.test.run(self.command(*args), env=self.env, data=data, error=error)

    def fixture(self, name: str, content: str) -> str:
        path = self.work / name
        path.write_text(content)
        return self.test.run(["nix", "store", "add-path", path]).decode().strip()

    def graph(self, *roots: str, cache: str | None = None) -> bytes:
        args = ["nix", "path-info", "--json", "--json-format", "1", "--recursive"]
        if cache is not None:
            args += ["--store", cache]
        return self.test.run([*args, *roots])

    def upload(self, graph: bytes, *, key: str | None = None, error: str | None = None) -> None:
        options = [] if key is None else ["--require-signature-key", key]
        self.run("upload", *options, "reference-graph", "-", data=graph, error=error)


@contextmanager
def local_store(test: Journey, binary: Path) -> Iterator[Store]:
    # Short paths fit AF_UNIX's smaller Darwin address limit.
    with tempfile.TemporaryDirectory(prefix="sv-e2e.", dir="/tmp") as directory:
        work = Path(directory)
        for name in ("blobs", "chunks"):
            (work / name).mkdir()
        env = dict(
            test.env,
            BLOB_STORE_ADDR=f"objectstore+file:{work}/blobs",
            CHUNK_STORE_ADDR=f"objectstore+file:{work}/chunks",
            DIRECTORY_SERVICE_ADDR=f"redb:{work}/dirs.redb",
            PATH_INFO_SERVICE_ADDR=f"redb:{work}/paths.redb",
        )
        yield Store(test, binary, work, env)


def import_and_publish(test: Journey, binary: Path) -> None:
    with local_store(test, binary) as store:
        work = store.work
        root = store.fixture("content", "SuperVM verified closure\n")
        graph, entries = graph_entries(store.graph(root))
        size = entries[0]["narSize"]
        require(type(size) is int, "invalid NAR size")
        assert isinstance(size, int)
        entries[0]["narSize"] = size + 1
        store.upload(
            json.dumps(graph).encode(), error="ingested NAR size or hash does not match metadata"
        )

        # Sign a disposable binary cache; never modify the host store's signatures.
        for name in ("trusted", "other"):
            test.run(
                [
                    "nix-store",
                    "--generate-binary-cache-key",
                    "supervm-e2e-1",
                    work / f"{name}.secret",
                    work / f"{name}.public",
                ]
            )
        cache = f"file://{work}/cache"
        test.run(["nix", "copy", "--to", f"{cache}?secret-key={work}/trusted.secret", root])
        signed = store.graph(root, cache=cache)
        graph, entries = graph_entries(signed)
        require(bool(entries[0].get("signatures")), "cache did not sign the closure")
        trusted = (work / "trusted.public").read_text().strip()
        other = (work / "other.public").read_text().strip()
        store.upload(signed, key=other, error="no trusted NAR signature")
        entries[0]["narSize"] = size + 1
        store.upload(json.dumps(graph).encode(), key=trusted, error="no trusted NAR signature")
        entries[0]["narSize"] = size
        entries[0]["signatures"] = []
        unsigned = json.dumps(graph).encode()
        store.upload(unsigned, key=trusted, error="no trusted NAR signature")
        store.upload(signed, key=trusted)
        store.upload(signed, key=trusted)  # Retry is idempotent.
        store.upload(unsigned, key=trusted, error="no trusted NAR signature")

        index, rebuilt = work / "index", work / "rebuilt"
        store.run("index", index)
        store.run("index", rebuilt)
        data = index.read_bytes()
        require(data == rebuilt.read_bytes(), "index rebuild changed immutable bytes")
        require(
            data[:8] == b"SNIXMIX1" and struct.unpack_from("<Q", data, 104)[0] == len(data),
            "invalid published index header",
        )
        require(Path(root).name.encode() in data, "imported closure absent from index")

        # Create the publisher's staging collision in the process that execs it.
        sentinel = work / "sentinel"
        sentinel.write_text("keep")
        test.run(
            [
                "bash",
                "-ec",
                'ln -s "$1/sentinel" "$1/index.index.tmp.$$"; shift; exec "$@"',
                "_",
                work,
                *store.command("index", index),
            ],
            env=store.env,
            error="AlreadyExists",
        )
        require(
            index.read_bytes() == data and sentinel.read_text() == "keep",
            "failed publication changed existing files",
        )
        occupied = work / "occupied"
        occupied.mkdir()
        store.run("index", occupied, error="Is a directory")
        require(
            not list(work.glob("occupied.index.tmp.*")), "failed publication leaked staging file"
        )


def authorized_reads(test: Journey, binary: Path) -> None:
    with local_store(test, binary) as store:
        allowed = store.fixture("allowed", "authorized content\n")
        hidden = store.fixture("hidden", "other store content\n")
        absent = store.fixture("absent", "never imported\n")
        alias = allowed.rsplit("-", 1)[0] + "-alias"
        endpoint = store.work / "store.sock"
        with test.service(store.command("daemon", "-l", endpoint), env=store.env) as backend:
            backend.ready(endpoint.is_socket)
            for key in (
                "BLOB_STORE_ADDR",
                "CHUNK_STORE_ADDR",
                "DIRECTORY_SERVICE_ADDR",
                "PATH_INFO_SERVICE_ADDR",
            ):
                store.env[key] = f"grpc+unix:{endpoint}"
            store.upload(store.graph(allowed, hidden))
            metadata: list[str | Path] = [binary, "supervm", "metadata"]
            test.run(
                [*metadata, "--closure-root", allowed],
                env=store.env,
                error="explicit guest listener address",
            )
            test.run(
                [*metadata, "-l", "127.0.0.1:0", "--closure-root", allowed],
                env=store.env,
                error="Unix socket path or native vsock",
            )
            rejected = store.work / "rejected.sock"
            for root, reason in (
                ("not-a-store-path", "InvalidInput"),
                (alias, "missing closure path"),
            ):
                test.run(
                    [*metadata, "-l", rejected, "--closure-root", root], env=store.env, error=reason
                )
                require(not rejected.exists(), "failed admission published an endpoint")

            endpoint = store.work / "meta.sock"
            with test.service(
                [*metadata, "-l", endpoint, "--closure-root", allowed], env=store.env
            ) as server:
                server.ready(endpoint.is_socket)
                remote = f"unix://{endpoint}"
                info = cast(
                    dict[str, Json],
                    json.loads(test.run(["nix", "store", "info", "--json", "--store", remote])),
                )
                require(info.get("trusted") is False, "guest connection was marked trusted")
                test.run(["nix", "path-info", "--store", remote, allowed])
                expected = test.run(["nix", "store", "dump-path", allowed])
                actual = test.run(["nix", "store", "dump-path", "--store", remote, allowed])
                require(actual == expected, "guest NAR bytes differ from the realized closure")
                for denied in (hidden, alias):
                    for operation in (["path-info"], ["store", "dump-path"]):
                        test.run(["nix", *operation, "--store", remote, denied], error="error:")
                test.run(["nix", "copy", "--to", remote, hidden], error="error:")
                test.run(["nix", "path-info", "--store", remote, allowed])

                # The whole-store view answers for everything, on its own socket.
                shared = store.work / "shared.sock"
                with test.service(
                    [*metadata, "-l", shared, "--whole-store"], env=store.env
                ) as whole:
                    whole.ready(shared.is_socket)
                    for path in (allowed, hidden):
                        test.run(["nix", "path-info", "--store", f"unix://{shared}", path])
                    test.run(
                        ["nix", "path-info", "--store", f"unix://{shared}", alias], error="error:"
                    )
                    test.run(["nix", "copy", "--to", f"unix://{shared}", absent], error="error:")
                test.run(
                    [*metadata, "-l", rejected, "--whole-store", "--closure-root", allowed],
                    env=store.env,
                    error="cannot be used with",
                )
                with socket.socket(socket.AF_UNIX) as client:
                    client.settimeout(4)
                    client.connect(str(endpoint))
                    client.sendall(b"partial")
                    server.child.terminate()
                    try:
                        require(client.recv(1) == b"", "stalled handshake survived shutdown")
                    except ConnectionResetError:
                        pass
                    require(server.child.wait(timeout=4) == 0, "metadata shutdown failed")


def worker_lifecycle(test: Journey, binary: Path) -> None:
    with local_store(test, binary) as store:
        work = store.work
        endpoint, marker = work / "fs.sock", work / "ready"
        worker = store.command("virtiofs")
        test.run(
            [*worker, "--ready-file", marker, "--dax-backing-dir", work / "absent", endpoint],
            env=store.env,
            error="--whole-store",
        )
        require(
            not any(p.exists() for p in (endpoint, marker, work / "absent")),
            "a worker without a chosen view created resources",
        )
        root = store.fixture("content", "SuperVM worker lifecycle\n")
        store.upload(store.graph(root))
        store.run("index", work / "index")
        worker += ["--closure-root", root]
        for collision in ("endpoint", "marker"):
            endpoint, marker = work / f"{collision}.sock", work / f"{collision}.ready"
            occupied = endpoint if collision == "endpoint" else marker
            occupied.write_text("keep")
            test.run(
                [*worker, "--no-dax", "--ready-file", marker, endpoint],
                env=store.env,
                error="NewListener" if collision == "endpoint" else "AlreadyExists",
            )
            require(occupied.read_text() == "keep", "worker overwrote an occupied path")
            require(
                not marker.with_suffix(".ready.staging").exists(), "readiness staging file leaked"
            )
            if collision == "endpoint":
                require(not marker.exists(), "failed worker advertised readiness")

        domain = f"e2e-{secrets.token_hex(8)}"
        cache = Path(f"/dev/shm/supervm-{os.geteuid()}/domain-{domain}")
        endpoint, marker = work / "live.sock", work / "live.ready"
        try:
            with test.service(
                [
                    *worker,
                    "--metadata-index",
                    work / "index",
                    "--dax-cache-domain",
                    domain,
                    "--ready-file",
                    marker,
                    endpoint,
                ],
                env=store.env,
            ) as process:
                process.ready(marker.is_file)
                require(
                    marker.read_bytes() == b"ready\n" and endpoint.is_socket(),
                    "invalid worker readiness",
                )
                require(
                    test.run(["stat", "-f", "-c", "%T", cache]).strip() == b"tmpfs",
                    "default cache is not tmpfs",
                )
                store.run(
                    "dax-cache-prune",
                    cache,
                    error="DAX cache is in use by a worker or maintenance process",
                )
            # After the worker releases its lease, exercise reclamation and retry.
            generation = cache / "gen-0"
            generation.mkdir()
            blob = generation / ("1" * 64)
            link = generation / ("2" * 64)
            sentinel = work / "sentinel"
            sentinel.write_bytes(b"keep")
            blob.write_bytes(b"data")
            link.symlink_to(sentinel)
            (generation / "unrelated").write_bytes(b"keep")
            staging = cache / ".locks/f.tmp"
            staging.write_bytes(b"part")
            require(
                store.run("dax-cache-prune", cache).strip()
                == b"dry_run entries=1 logical_bytes=4 staging_entries=1 staging_logical_bytes=4",
                "incorrect reclaim estimate",
            )
            require(blob.exists() and staging.exists(), "dry run removed cache files")
            store.run("dax-cache-prune", cache, "--all-vms-stopped")
            require(not blob.exists() and not staging.exists(), "reclaim left cache contents")
            require(
                link.is_symlink()
                and sentinel.read_bytes() == b"keep"
                and (generation / "unrelated").read_bytes() == b"keep",
                "reclaim touched unrelated files",
            )
            require(
                store.run("dax-cache-prune", cache, "--all-vms-stopped").strip()
                == b"pruned entries=0 logical_bytes=0 staging_entries=0 staging_logical_bytes=0",
                "reclaim retry was not idempotent",
            )
        finally:
            shutil.rmtree(cache, ignore_errors=True)
