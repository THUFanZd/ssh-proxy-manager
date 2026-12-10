"""Keep the remote proxy address stable while SSH replaces its backend."""

import asyncio
import base64
import json
import os
import re
import select
import socket
import struct
import subprocess
import sys
import time
from contextlib import suppress


LOOPBACK = "127.0.0.1"
UID = os.getuid()


def backend_identity(port):
    rows = subprocess.check_output(
        ["ss", "-Hltne", f"sport = :{port}"], text=True, timeout=2
    ).splitlines()
    for row in rows:
        fields = row.split()
        if len(fields) < 5 or fields[3] != f"{LOOPBACK}:{port}":
            continue
        attributes = dict(field.split(":", 1) for field in fields[5:] if ":" in field)
        if attributes.get("uid", "0") == str(UID) and "ino" in attributes and "sk" in attributes:
            return f"{attributes['ino']}:{attributes['sk']}"
    return None


def check_route(request):
    port = request["backend"]
    identity = request["identity"]
    if backend_identity(port) != identity:
        raise ValueError("The SSH backend no longer has the verified listener.")
    return port, identity


async def copy_stream(reader, writer):
    while data := await reader.read(65536):
        writer.write(data)
        await writer.drain()
    writer.write_eof()


class Relay:
    def __init__(self, owner):
        self.owner = owner
        self.route = None
        self.finished = asyncio.Event()

    async def forward(self, reader, writer):
        upstream = None
        copies = []
        try:
            route = self.route
            if route is None:
                return
            port, identity = route
            if await asyncio.to_thread(backend_identity, port) != identity:
                return
            incoming, upstream = await asyncio.wait_for(asyncio.open_connection(LOOPBACK, port), 3)
            if await asyncio.to_thread(backend_identity, port) != identity:
                return
            copies = [
                asyncio.create_task(copy_stream(reader, upstream)),
                asyncio.create_task(copy_stream(incoming, writer)),
            ]
            await asyncio.gather(*copies)
        except (OSError, asyncio.TimeoutError, subprocess.SubprocessError):
            pass
        finally:
            for task in copies:
                task.cancel()
            for stream in (writer, upstream):
                if stream is not None:
                    stream.close()
            if copies:
                await asyncio.gather(*copies, return_exceptions=True)

    async def control(self, reader, writer):
        try:
            credentials = writer.get_extra_info("socket").getsockopt(
                socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i")
            )
            if struct.unpack("3i", credentials)[1] != UID:
                return
            request = json.loads(await asyncio.wait_for(reader.readline(), 2))
            if request["owner"] != self.owner:
                response = {"status": "Occupied"}
            elif request["action"] == "activate":
                self.route = await asyncio.to_thread(check_route, request)
                response = {"status": "Active", "backend": self.route[0]}
            elif request["action"] == "status":
                route = self.route
                active = route and await asyncio.to_thread(backend_identity, route[0]) == route[1]
                response = {"status": "Active", "backend": route[0]} if active else {"status": "Waiting"}
            elif request["action"] == "stop":
                response = {"status": "Stopped"}
            else:
                raise ValueError("Unknown relay command.")
            writer.write(json.dumps(response).encode() + b"\n")
            await writer.drain()
            if response["status"] == "Stopped":
                self.finished.set()
        except (OSError, ValueError, KeyError, asyncio.TimeoutError, subprocess.SubprocessError) as exc:
            with suppress(OSError):
                writer.write(json.dumps({"status": "Error", "message": str(exc)}).encode() + b"\n")
                await writer.drain()
        finally:
            writer.close()

    async def serve(self, port, address, ready):
        # Bind both addresses before acknowledging startup. A different owner's listener is left alone.
        async with await asyncio.start_server(self.forward, LOOPBACK, port):
            async with await asyncio.start_unix_server(self.control, address, limit=4096):
                ready.write(b"OK")
                ready.close()
                await self.finished.wait()


def control_request(address, request):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
        client.settimeout(5)
        try:
            client.connect(address)
        except ConnectionRefusedError:
            return {"status": "Missing"}
        _, peer_uid, _ = struct.unpack(
            "3i", client.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i"))
        )
        if peer_uid != UID:
            return {"status": "Occupied"}
        client.sendall(json.dumps(request).encode() + b"\n")
        with client.makefile("rb") as stream:
            return json.loads(stream.readline(4096))


def start_relay(port, address, owner):
    read_fd, write_fd = os.pipe()
    if os.fork() == 0:
        os.close(read_fd)
        os.setsid()
        with open(os.devnull, "rb+") as null:
            for fd in (0, 1, 2):
                os.dup2(null.fileno(), fd)
        with os.fdopen(write_fd, "wb", buffering=0) as ready:
            try:
                asyncio.run(Relay(owner).serve(port, address, ready))
            except OSError as exc:
                if not ready.closed:
                    with suppress(OSError):
                        ready.write(str(exc).encode()[:512])
        os._exit(0)
    os.close(write_fd)
    try:
        if not select.select([read_fd], [], [], 4)[0]:
            raise TimeoutError("The remote relay did not acknowledge startup.")
        return os.read(read_fd, 512).decode(errors="replace")
    finally:
        os.close(read_fd)


def run(request):
    port = request["port"]
    if not isinstance(port, int) or not 1024 <= port <= 65535:
        raise ValueError("Invalid relay port.")
    if not re.fullmatch("[a-f0-9]{32}", request["owner"]):
        raise ValueError("Invalid relay owner identifier.")
    action = request["action"]
    if action in {"probe", "activate"}:
        backend = request["backend"]
        if not isinstance(backend, int) or not 1024 <= backend <= 65535 or backend == port:
            raise ValueError("Invalid SSH backend port.")
    if action == "probe":
        identity = backend_identity(backend)
        if identity is None:
            raise ValueError("Could not verify the allocated SSH listener.")
        with socket.create_connection((LOOPBACK, backend), timeout=3):
            pass
        if backend_identity(backend) != identity:
            raise ValueError("The SSH backend changed during the check.")
        return {"status": "Probed", "identity": identity}

    address = f"\0ssh-proxy-manager-{UID}-{port}"
    response = control_request(address, request)
    if response["status"] != "Missing" or action != "activate":
        return response
    check_route(request)
    detail = start_relay(port, address, request["owner"])
    response = control_request(address, request)
    if response["status"] == "Missing":
        return {"status": "Error", "message": detail}
    return response


if __name__ == "__main__":
    try:
        result = run(json.loads(base64.b64decode(sys.argv[1])))
    except (OSError, ValueError, KeyError, TimeoutError, subprocess.SubprocessError) as error:
        result = {"status": "Error", "message": str(error)}
    print("SSH_PROXY_RELAY=" + json.dumps(result), flush=True)
