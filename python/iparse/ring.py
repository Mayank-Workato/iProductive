"""Rolling window of a track's 16 kHz audio, addressed by the track's sample index.

Chunks carry the index of their first sample (audio topic), so a dropped chunk leaves silence in its place
instead of shifting everything after it. Times are seconds since the track's first sample, the same clock as
the speech topic's start and end.
"""
from __future__ import annotations

from array import array

RATE = 16_000


class AudioRing:
    def __init__(self, capacity_seconds: float = 120.0, rate: int = RATE):
        self.rate = rate
        self.capacity = int(capacity_seconds * rate)
        self.buf = array("f")
        self.first = 0          # track index of buf[0]

    @property
    def end(self) -> int:
        return self.first + len(self.buf)

    @property
    def total_seconds(self) -> float:
        return self.end / self.rate

    def append(self, samples: array | bytes, index: int | None = None) -> None:
        if isinstance(samples, (bytes, bytearray, memoryview)):
            a = array("f")
            a.frombytes(bytes(samples))
            samples = a
        if index is None:
            index = self.end
        if not self.buf and self.first == 0 and index > 0:
            self.first = index
        if index > self.end:
            gap = index - self.end
            if gap >= self.capacity:
                self.buf = array("f")
                self.first = index
            else:
                self.buf.extend(array("f", bytes(4 * gap)))
        elif index < self.end:
            skip = self.end - index      # repeated or late audio we already hold
            if skip >= len(samples):
                return
            samples = samples[skip:]
        self.buf.extend(samples)
        if len(self.buf) > self.capacity + self.capacity // 4:
            drop = len(self.buf) - self.capacity
            del self.buf[:drop]
            self.first += drop

    def slice(self, start: float, end: float) -> array | None:
        """Audio between two track times, clamped to what is still held. None if nothing is."""
        lo = max(int(start * self.rate), self.first)
        hi = min(int(-(-end * self.rate // 1)), self.end)
        if hi <= lo:
            return None
        return self.buf[lo - self.first:hi - self.first]
