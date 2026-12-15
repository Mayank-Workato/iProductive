"""System-clock timestamps (UTC milliseconds) and a monotonic clock for ordering."""
import time


def now_ms() -> int:
    return time.time_ns() // 1_000_000


def mono_ns() -> int:
    return time.monotonic_ns()
