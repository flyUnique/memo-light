"""Add fixed propagation delay to both directions of a local test relay."""
import argparse
import asyncio
from contextlib import suppress
import math


async def bridge(client_reader, client_writer, relay_port, delay):
    writers = [client_writer]
    tasks = []
    loop = asyncio.get_running_loop()

    def forward(reader, writer):
        # Each chunk has its own deadline so concurrent writes share the same delay.
        queue = asyncio.Queue(maxsize=64)

        async def receive():
            while True:
                data = await reader.read(64 * 1024)
                await queue.put((loop.time() + delay, data))
                if not data:
                    return

        async def send():
            while True:
                deadline, data = await queue.get()
                await asyncio.sleep(max(0, deadline - loop.time()))
                if not data:
                    writer.write_eof()
                    return
                writer.write(data)
                await writer.drain()

        tasks.extend((asyncio.create_task(receive()), asyncio.create_task(send())))

    try:
        relay_reader, relay_writer = await asyncio.open_connection("127.0.0.1", relay_port)
        writers.append(relay_writer)
        forward(client_reader, relay_writer)
        forward(relay_reader, client_writer)
        await asyncio.gather(*tasks)
    except OSError:
        pass
    finally:
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        for writer in writers:
            writer.close()
        for writer in writers:
            with suppress(OSError):
                await writer.wait_closed()


async def serve(relay_port, delay):
    async def connect(reader, writer):
        await bridge(reader, writer, relay_port, delay)

    server = await asyncio.start_server(connect, "127.0.0.1", 0)
    async with server:
        print("Test relay delay listening on", server.sockets[0].getsockname()[1], flush=True)
        await server.serve_forever()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("relay_port", type=int)
    parser.add_argument("delay_ms", type=float)
    args = parser.parse_args()
    if not 1 <= args.relay_port <= 65535 or not math.isfinite(args.delay_ms) or args.delay_ms <= 0:
        parser.error("expected a valid relay port and a positive finite delay in milliseconds")
    asyncio.run(serve(args.relay_port, args.delay_ms / 1000))
