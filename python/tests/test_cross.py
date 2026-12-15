"""Python talking to the Swift iOSService over the channel.

Needs a built iOSService: `swift build` puts it in .build/debug. Set PC_IOSSERVICE to use
another binary (for example the one inside the bundle). Skipped when none is found.
"""
import asyncio
import os
import shutil
import statistics
import subprocess
import tempfile
import time
import unittest
from array import array
from pathlib import Path

from pc_common.channel import ChannelError, Client
from pc_common.paths import Paths

ROOT = Path(__file__).resolve().parents[2]


def find_binary() -> Path | None:
    env = os.environ.get("PC_IOSSERVICE")
    for c in [env, ROOT / ".build/debug/iOSService", ROOT / ".build/release/iOSService"]:
        if c and Path(c).is_file():
            return Path(c)
    return None


BIN = find_binary()


@unittest.skipIf(BIN is None, "iOSService is not built")
class CrossLanguageTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="pcx", dir="/tmp")
        self.paths = Paths(self.dir)
        self.proc = subprocess.Popen([str(BIN), "--home", self.dir],
                                     stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        sock = self.paths.socket("iosservice")
        for _ in range(200):
            if sock.exists():
                break
            time.sleep(0.01)
        self.assertTrue(sock.exists(), "iOSService did not open its socket")

    def tearDown(self):
        self.proc.terminate()
        try:
            self.proc.wait(5)
        except subprocess.TimeoutExpired:
            self.proc.kill()
        self.proc.stderr.close()
        shutil.rmtree(self.dir, ignore_errors=True)

    def test_health_echo_and_errors(self):
        async def go():
            c = await Client("iosservice", self.paths).connect()
            health = await c.call("health.ping")
            self.assertEqual(health["app"], "iosservice")
            self.assertEqual(health["status"], "ok")
            self.assertEqual(health["pid"], self.proc.pid)
            body, payload = await c.request("test.echo", {"text": "Grüße, été"}, b"\x00\xff")
            self.assertEqual(body["got"]["text"], "Grüße, été")
            self.assertEqual(payload, b"\x00\xff")
            with self.assertRaises(ChannelError) as e:
                await c.call("no.such.method")
            self.assertEqual(e.exception.code, "unknown_method")

            times = []
            for i in range(500):
                t = time.perf_counter()
                await c.call("test.echo", {"i": i})
                times.append((time.perf_counter() - t) * 1000)
            times.sort()
            p50, p95 = statistics.median(times), times[int(len(times) * 0.95)]
            print(f"\n  round trip Python→Swift p50 {p50:.2f} ms, p95 {p95:.2f} ms")
            self.assertLess(p95, 5.0)
            await c.close()
        asyncio.run(go())

    def test_audio_delay(self):
        async def go():
            c = await Client("iosservice", self.paths).connect()
            got = []
            done = asyncio.Event()

            def on_audio(body, payload):
                got.append((time.time() * 1000, time.monotonic_ns(), body, payload))
                if len(got) >= 100:
                    done.set()

            await c.subscribe("audio", on_audio, {"track": "mic"})
            await c.call("test.tone.start", {"track": "mic", "chunk_ms": 20, "duration_ms": 2000})
            await asyncio.wait_for(done.wait(), 10)
            await c.call("test.tone.stop")

            seqs = [b["seq"] for _, _, b, _ in got]
            self.assertEqual(seqs, list(range(len(seqs))), "no gaps or reordering")
            delays = []
            for recv_ms, recv_mono, body, payload in got:
                samples = array("f")
                samples.frombytes(payload)
                self.assertEqual(len(samples), body["frames"])
                self.assertEqual(body["frames"], 320)
                self.assertLessEqual(max(abs(x) for x in samples), 0.21)
                # Both processes read the same monotonic clock, so this is the delay from the
                # end of the audio chunk to its arrival in Python.
                end_mono = body["mono_ns"] + 20_000_000
                delays.append((recv_mono - end_mono) / 1e6)
            delays.sort()
            p50, p95 = statistics.median(delays), delays[int(len(delays) * 0.95)]
            print(f"\n  audio Swift→Python delay p50 {p50:.2f} ms, p95 {p95:.2f} ms")
            self.assertLess(p95, 50.0)
            await c.close()
        asyncio.run(go())


if __name__ == "__main__":
    unittest.main()
