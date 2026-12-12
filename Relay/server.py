#!/usr/bin/env python3
"""光影拾记的临时 TLS 中继服务，仅在两端之间转发加密数据。"""
import argparse
import asyncio
import contextlib
import hashlib
import hmac
import os
import re
import ssl
import uuid

CHUNK = 64 * 1024
HEX_KEY = re.compile(rb"[0-9a-fA-F]{64}")


class Room:
    def __init__(self, digest):
        self.digest = digest
        loop = asyncio.get_running_loop()
        self.peer = loop.create_future()
        self.finished = loop.create_future()


class Relay:
    def __init__(self, access_key, max_connections=128, room_ttl=120, idle=600,
                 max_session_bytes=64 * 1024 ** 3):
        if not HEX_KEY.fullmatch(access_key):
            raise ValueError("access key must contain 64 hex digits")
        self.access_key = bytes.fromhex(access_key.decode("ascii"))
        self.max_connections = max_connections
        self.room_ttl = room_ttl
        self.idle = idle
        self.max_session_bytes = max_session_bytes
        self.connections = 0
        self.rooms = {}

    async def handle(self, reader, writer):
        if self.connections >= self.max_connections:
            writer.close()
            return
        self.connections += 1
        try:
            line = await asyncio.wait_for(reader.readuntil(b"\n"), 5)
            fields = line[:-1].split(b" ")
            if not fields or fields[0] != b"MLR1" or len(fields) not in (4, 5):
                raise ValueError
            room_id = str(uuid.UUID(fields[2].decode("ascii"))).encode("ascii")
            if fields[2] != room_id or not HEX_KEY.fullmatch(fields[3]):
                raise ValueError
            secret = bytes.fromhex(fields[3].decode("ascii"))
            if fields[1] == b"HOST" and len(fields) == 5:
                if not HEX_KEY.fullmatch(fields[4]) or not hmac.compare_digest(
                    bytes.fromhex(fields[4].decode("ascii")), self.access_key
                ):
                    raise ValueError
                await self.host(room_id, secret, reader, writer)
            elif fields[1] == b"JOIN" and len(fields) == 4:
                await self.join(room_id, secret, reader, writer)
            else:
                raise ValueError
        except (ValueError, asyncio.LimitOverrunError):
            writer.write(b"X")
        except (OSError, EOFError, asyncio.TimeoutError):
            pass
        finally:
            self.connections -= 1
            writer.close()
            with contextlib.suppress(OSError, asyncio.TimeoutError):
                await asyncio.wait_for(writer.wait_closed(), 2)

    async def host(self, room_id, digest, reader, writer):
        if room_id in self.rooms:
            raise ValueError
        room = Room(digest)
        self.rooms[room_id] = room
        # Watch host EOF while waiting so cancellation releases the room immediately.
        early_data = asyncio.create_task(reader.read(1))
        try:
            writer.write(b"R")
            await writer.drain()
            done, _ = await asyncio.wait((early_data, room.peer), timeout=self.room_ttl,
                                         return_when=asyncio.FIRST_COMPLETED)
            if early_data in done or room.peer not in done:
                return
            early_data.cancel()
            await asyncio.gather(early_data, return_exceptions=True)
            peer_reader, peer_writer = room.peer.result()
            writer.write(b"M")
            peer_writer.write(b"M")
            await asyncio.gather(writer.drain(), peer_writer.drain())
            await self.bridge(reader, writer, peer_reader, peer_writer)
        finally:
            early_data.cancel()
            await asyncio.gather(early_data, return_exceptions=True)
            if self.rooms.get(room_id) is room:
                del self.rooms[room_id]
            if not room.finished.done():
                room.finished.set_result(None)

    async def join(self, room_id, ticket, reader, writer):
        room = self.rooms.get(room_id)
        if room is None or room.peer.done() or not hmac.compare_digest(
            room.digest, hashlib.sha256(ticket).digest()
        ):
            raise ValueError
        # No await between checking the ticket and claiming the single join slot.
        room.peer.set_result((reader, writer))
        await asyncio.shield(room.finished)

    async def bridge(self, first_reader, first_writer, second_reader, second_writer):
        loop = asyncio.get_running_loop()
        last_activity = loop.time()
        transferred = 0
        # The idle watcher also bounds each stalled drain, even if the reverse pump is busy.
        writing_since = [None, None]

        async def pump(reader, writer, direction):
            nonlocal last_activity, transferred
            while True:
                data = await reader.read(CHUNK)
                if not data:
                    return
                transferred += len(data)
                if transferred > self.max_session_bytes:
                    return
                last_activity = loop.time()
                writer.write(data)
                writing_since[direction] = last_activity
                await writer.drain()
                writing_since[direction] = None

        async def watch_idle():
            while True:
                oldest = last_activity
                for started in writing_since:
                    if started is not None:
                        oldest = min(oldest, started)
                remaining = self.idle - (loop.time() - oldest)
                if remaining <= 0:
                    return
                await asyncio.sleep(remaining)

        tasks = [asyncio.create_task(pump(first_reader, second_writer, 0)),
                 asyncio.create_task(pump(second_reader, first_writer, 1)),
                 asyncio.create_task(watch_idle())]
        try:
            await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)


def tls_context(cert, key):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.set_ciphers("ECDHE+AESGCM:ECDHE+CHACHA20")
    context.load_cert_chain(cert, key)
    return context


async def serve(args, access_key):
    relay = Relay(access_key, max_connections=args.max_connections,
                  idle=args.idle_seconds, max_session_bytes=args.max_session_gib * 1024 ** 3)
    service = await asyncio.start_server(
        relay.handle, args.bind, args.port, ssl=tls_context(args.cert, args.key),
        ssl_handshake_timeout=5, limit=512, backlog=64,
    )
    async with service:
        print("光影拾记中继正在监听 TCP 端口", service.sockets[0].getsockname()[1], flush=True)
        await service.serve_forever()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cert", required=True, help="TLS certificate chain in PEM format")
    parser.add_argument("--key", required=True, help="TLS private key in PEM format")
    parser.add_argument("--bind", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8443)
    parser.add_argument("--max-connections", type=int, default=128)
    parser.add_argument("--idle-seconds", type=int, default=600)
    parser.add_argument("--max-session-gib", type=int, default=64)
    args = parser.parse_args()
    key = os.environ.get("MEMOLIGHT_RELAY_ACCESS_KEY", "").encode("utf-8")
    if not HEX_KEY.fullmatch(key):
        parser.error("set MEMOLIGHT_RELAY_ACCESS_KEY to a 64-hex-digit operator key")
    if not 0 <= args.port <= 65535 or min(args.max_connections, args.idle_seconds, args.max_session_gib) <= 0:
        parser.error("invalid port or resource limit")
    try:
        asyncio.run(serve(args, key))
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
