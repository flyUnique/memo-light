import asyncio
import hashlib
import os
from pathlib import Path
import ssl
import subprocess
import tempfile
import unittest
import uuid

from server import Relay, tls_context


class RelayTests(unittest.IsolatedAsyncioTestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        key = Path(cls.temp.name) / "key.pem"
        cert = Path(cls.temp.name) / "cert.pem"
        config = Path(cls.temp.name) / "cert.cnf"
        config.write_text("[req]\nprompt=no\ndistinguished_name=dn\nx509_extensions=ext\n"
                          "[dn]\nCN=localhost\n[ext]\nsubjectAltName=DNS:localhost\n"
                          "basicConstraints=critical,CA:TRUE\nsubjectKeyIdentifier=hash\n"
                          "keyUsage=critical,digitalSignature,keyEncipherment,keyCertSign\n"
                          "extendedKeyUsage=serverAuth\n")
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                        "-keyout", str(key), "-out", str(cert), "-days", "1", "-config", str(config)],
                       stderr=subprocess.DEVNULL, check=True)
        cls.server_tls = tls_context(cert, key)
        cls.client_tls = ssl.create_default_context(cafile=str(cert))

    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()

    async def asyncSetUp(self):
        self.key = os.urandom(32).hex()
        self.ticket = os.urandom(32)
        self.room = str(uuid.uuid4())
        self.relay = Relay(self.key.encode("ascii"))
        self.service = await asyncio.start_server(self.relay.handle, "127.0.0.1", 0,
                                                  ssl=self.server_tls, limit=512)
        self.port = self.service.sockets[0].getsockname()[1]
        self.writers = []

    async def asyncTearDown(self):
        for writer in self.writers:
            writer.close()
        await asyncio.gather(*(w.wait_closed() for w in self.writers), return_exceptions=True)
        self.service.close()
        await self.service.wait_closed()

    async def connect(self, line):
        reader, writer = await asyncio.open_connection("127.0.0.1", self.port, ssl=self.client_tls,
                                                       server_hostname="localhost")
        self.writers.append(writer)
        writer.write(line.encode("ascii") + b"\n")
        await writer.drain()
        return reader, writer

    async def host(self, key=None):
        digest = hashlib.sha256(self.ticket).hexdigest()
        return await self.connect(f"MLR1 HOST {self.room} {digest} {key or self.key}")

    async def join(self, ticket=None):
        return await self.connect(f"MLR1 JOIN {self.room} {(ticket or self.ticket).hex()}")

    async def handshake(self):
        host_reader, host_writer = await self.host()
        self.assertEqual(await host_reader.readexactly(1), b"R")
        join_reader, join_writer = await self.join()
        for reader in (host_reader, join_reader):
            self.assertEqual(await reader.readexactly(1), b"M")
        return host_reader, host_writer, join_reader, join_writer

    async def test_pumps_do_not_spawn_a_task_for_each_chunk(self):
        # Both directions can stream many chunks through the same bounded set of pumps.
        class Chunks:
            def __init__(self):
                self.remaining = 200
                self.bytes = 0
                self.writers = set()

            async def read(self, _):
                if not self.remaining:
                    return b""
                self.remaining -= 1
                return b"photo"

            def write(self, data):
                self.bytes += len(data)

            async def drain(self):
                self.writers.add(asyncio.current_task())
                await asyncio.sleep(0)

        source, target = Chunks(), Chunks()
        await self.relay.bridge(source, source, target, target)
        self.assertEqual((source.bytes, target.bytes), (1000, 1000))
        self.assertEqual(len(target.writers), 1)

    async def test_blocked_direction_times_out_even_with_reverse_traffic(self):
        class Peer:
            def __init__(self, slow):
                self.slow = slow
                self.cancelled = False

            async def read(self, _):
                await asyncio.sleep(0.005)
                return b"photo"

            def write(self, data):
                pass

            async def drain(self):
                if self.slow:
                    try:
                        await asyncio.Future()
                    except asyncio.CancelledError:
                        self.cancelled = True
                        raise

        slow, fast = Peer(True), Peer(False)
        self.relay.idle = 0.05
        await asyncio.wait_for(self.relay.bridge(slow, slow, fast, fast), 1)
        self.assertTrue(slow.cancelled)

    async def test_payload_flows_both_ways_with_backpressure(self):
        host_reader, host_writer, join_reader, join_writer = await self.handshake()
        a, b = os.urandom(400_000), os.urandom(180_000)
        host_writer.write(a)
        join_writer.write(b)
        received = await asyncio.wait_for(asyncio.gather(
            host_reader.readexactly(len(b)), join_reader.readexactly(len(a))
        ), 4)
        self.assertEqual(received, [b, a])
        replay, _ = await self.join()
        self.assertEqual(await replay.read(1), b"X")
        host_writer.close()
        self.assertEqual(await asyncio.wait_for(join_reader.read(1), 2), b"")

    async def test_bad_key_wrong_ticket_and_duplicate_register_keep_room_usable(self):
        rejected, _ = await self.host(key="0" * 64)
        self.assertEqual(await rejected.read(1), b"X")
        host, _ = await self.host()
        self.assertEqual(await host.read(1), b"R")
        for attempt in (self.host, lambda: self.join(ticket=b"x" * 32)):
            rejected, _ = await attempt()
            self.assertEqual(await rejected.read(1), b"X")
        accepted, _ = await self.join()
        self.assertEqual(await accepted.read(1), b"M")

    async def test_expiry_and_host_disconnect_release_pending_room(self):
        self.relay.room_ttl = 0.08
        host, _ = await self.host()
        self.assertEqual(await host.read(1), b"R")
        self.assertEqual(await asyncio.wait_for(host.read(1), 2), b"")
        guest, _ = await self.join()
        self.assertEqual(await guest.read(1), b"X")
        host, writer = await self.host()
        self.assertEqual(await host.read(1), b"R")
        writer.close()
        await writer.wait_closed()
        for _ in range(50):
            if not self.relay.rooms:
                break
            await asyncio.sleep(0.01)
        self.assertFalse(self.relay.rooms)

    async def test_connection_cap_releases_after_cancelling_a_room(self):
        self.relay.max_connections = 1
        host, writer = await self.host()
        self.assertEqual(await host.read(1), b"R")
        extra, _ = await self.join()
        self.assertEqual(await asyncio.wait_for(extra.read(1), 2), b"")
        writer.close()
        await writer.wait_closed()
        for _ in range(50):
            if self.relay.connections == 0:
                break
            await asyncio.sleep(0.01)
        recovered, _ = await self.host()
        self.assertEqual(await recovered.read(1), b"R")

    async def test_oversized_requests_quota_and_idle_timeout(self):
        invalid, _ = await self.connect("A" * 513)
        self.assertEqual(await invalid.read(1), b"X")
        self.relay.max_session_bytes = 8
        host, writer, guest, _ = await self.handshake()
        writer.write(b"A" * 9)
        self.assertEqual(await asyncio.wait_for(guest.read(1), 2), b"")
        self.assertEqual(await asyncio.wait_for(host.read(1), 2), b"")
        self.room = str(uuid.uuid4())
        self.relay.idle = 0.1
        host, _, guest, _ = await self.handshake()
        self.assertEqual(await asyncio.wait_for(guest.read(1), 2), b"")
        self.assertEqual(await asyncio.wait_for(host.read(1), 2), b"")


if __name__ == "__main__":
    unittest.main()
