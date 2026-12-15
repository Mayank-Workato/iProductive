import asyncio
import json
import os
import shutil
import statistics
import tempfile
import time
import unittest
from pathlib import Path

from pc_common import channel
from pc_common.channel import ChannelError, Client, Server, decode, encode
from pc_common.paths import Paths
from pc_common.service import Service

FIXTURES = Path(__file__).resolve().parents[2] / "contracts" / "fixtures" / "frames.json"


def temp_paths() -> tuple[Paths, str]:
    d = tempfile.mkdtemp(prefix="pc", dir="/tmp")
    return Paths(d), d


class FrameTests(unittest.TestCase):
    def test_fixtures_decode_and_reencode(self):
        for case in json.loads(FIXTURES.read_text()):
            header, payload, used = decode(bytes.fromhex(case["frame_hex"]))
            self.assertEqual(header, case["header"], case["name"])
            self.assertEqual(payload.hex(), case["payload_hex"], case["name"])
            self.assertEqual(used, len(case["frame_hex"]) // 2)
            h2, p2, _ = decode(encode(case["header"], bytes.fromhex(case["payload_hex"])))
            self.assertEqual((h2, p2.hex()), (case["header"], case["payload_hex"]))

    def test_rejects_wrong_version_and_oversize(self):
        with self.assertRaises(channel.ProtocolError):
            decode(encode({"v": 2, "kind": "req"}))
        with self.assertRaises(channel.ProtocolError):
            encode({"v": 1}, b"x" * (channel.MAX_PAYLOAD + 1))

    def test_short_frame(self):
        frame = encode({"v": 1, "kind": "req", "id": 1})
        with self.assertRaises(channel.ProtocolError):
            decode(frame[:-1])


class Echo(Service):
    app = "istore"

    def __init__(self, paths):
        super().__init__(paths)
        self.server.handle("test.echo", self.echo)
        self.server.handle("test.fail", self.fail)

    async def echo(self, body, payload):
        return {"got": body}, payload

    async def fail(self, body, payload):
        raise ValueError("boom")


class ChannelTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.paths, self.dir = temp_paths()
        self.svc = Echo(self.paths)
        await self.svc.start()
        self.client = await Client("istore", self.paths).connect()

    async def asyncTearDown(self):
        await self.client.close()
        await self.svc.server.close()
        shutil.rmtree(self.dir, ignore_errors=True)

    async def test_socket_and_folder_are_private(self):
        self.assertEqual(os.stat(self.paths.run).st_mode & 0o777, 0o700)
        self.assertEqual(os.stat(self.paths.socket("istore")).st_mode & 0o777, 0o600)

    async def test_request_response_with_payload(self):
        body, payload = await self.client.request("test.echo", {"a": "é"}, b"\x00\x01")
        self.assertEqual(body, {"got": {"a": "é"}})
        self.assertEqual(payload, b"\x00\x01")

    async def test_errors(self):
        with self.assertRaises(ChannelError) as e:
            await self.client.call("nope")
        self.assertEqual(e.exception.code, "unknown_method")
        with self.assertRaises(ChannelError) as e:
            await self.client.call("test.fail")
        self.assertEqual(e.exception.code, "internal")
        # the server survives a failing handler
        self.assertEqual((await self.client.call("test.echo", {"x": 1}))["got"], {"x": 1})

    async def test_health(self):
        h = await self.client.call("health.ping")
        self.assertEqual((h["app"], h["status"], h["pid"]), ("istore", "ok", os.getpid()))

    async def test_subscribe_with_filter_and_unsubscribe(self):
        got = []
        sid = await self.client.subscribe("audio", lambda b, p: got.append((b["track"], p)), {"track": "mic"})
        self.svc.server.publish("audio", {"track": "system"}, b"s")
        self.svc.server.publish("audio", {"track": "mic"}, b"m")
        await asyncio.sleep(0.05)
        self.assertEqual(got, [("mic", b"m")])
        await self.client.unsubscribe(sid)
        await asyncio.sleep(0.05)
        self.svc.server.publish("audio", {"track": "mic"}, b"m2")
        await asyncio.sleep(0.05)
        self.assertEqual(len(got), 1)

    async def test_reconnects_and_resubscribes(self):
        got = []
        await self.client.subscribe("t", lambda b, p: got.append(b["n"]))
        await self.svc.server.close()
        self.svc = Echo(self.paths)
        await self.svc.start()
        for _ in range(100):
            if self.client.connected and self.svc.server.subscriber_count("t"):
                break
            await asyncio.sleep(0.02)
        self.svc.server.publish("t", {"n": 2})
        await asyncio.sleep(0.05)
        self.assertEqual(got, [2])
        self.assertEqual((await self.client.call("test.echo", {"k": 1}))["got"], {"k": 1})

    async def test_second_instance_refused(self):
        other = Echo(self.paths)
        with self.assertRaises(ChannelError):
            await other.start()

    async def test_round_trip_under_5_ms(self):
        times = []
        for _ in range(300):
            t = time.perf_counter()
            await self.client.call("test.echo", {"i": 1})
            times.append((time.perf_counter() - t) * 1000)
        p95 = statistics.quantiles(times, n=20)[18]
        self.assertLess(p95, 5.0, f"p95 {p95:.2f} ms")


class LossyTests(unittest.IsolatedAsyncioTestCase):
    async def test_slow_subscriber_drops_oldest_lossy_events(self):
        paths, d = temp_paths()
        try:
            srv = Server("istore", paths)
            await srv.start()
            r, w = await asyncio.open_unix_connection(str(paths.socket("istore")))
            w.write(encode({"v": 1, "kind": "sub", "id": 1, "topic": "audio", "body": {}}))
            await w.drain()
            await asyncio.sleep(0.05)
            # The test never reads, so the kernel buffer fills and the queue grows.
            chunk = b"\x00" * 64000
            for i in range(200):
                srv.publish("audio", {"seq": i}, chunk, lossy=True)
            await asyncio.sleep(0.05)
            self.assertGreater(srv.dropped, 0)
            conn = next(iter(srv.conns))
            self.assertLessEqual(conn.queued, channel.LOSSY_LIMIT)
            w.close()
            await srv.close()
        finally:
            shutil.rmtree(d, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()
