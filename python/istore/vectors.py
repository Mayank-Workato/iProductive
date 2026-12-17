"""Vector search over the `embedding` table, kept in memory while the store is unlocked.

Vectors are stored whole (float32) in the database. The in-memory index keeps only the first SEARCH_DIM
numbers of each, renormalised (EmbeddingGemma is trained so that its leading dimensions work on their
own), finds the best candidates with one matrix-vector product, then re-scores those with the full
vectors. The product uses Apple's Accelerate (cblas_sgemv) through ctypes, so no third-party package is
needed: about 20 ms for 200,000 vectors.
"""
from __future__ import annotations

import ctypes
import heapq
import math
from array import array

SEARCH_DIM = 256

_ROW_MAJOR, _NO_TRANS = 101, 111
try:
    _acc = ctypes.CDLL("/System/Library/Frameworks/Accelerate.framework/Accelerate")
    _sgemv = _acc.cblas_sgemv
    _sgemv.restype = None
    _sgemv.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_float,
                       ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p, ctypes.c_int, ctypes.c_float,
                       ctypes.c_void_p, ctypes.c_int]
except (OSError, AttributeError):  # not macOS: plain Python, slow but correct
    _sgemv = None


def floats(blob: bytes | memoryview) -> array:
    a = array("f")
    a.frombytes(bytes(blob))
    return a


def normalised(v, dim: int | None = None) -> array:
    v = v[:dim] if dim else v
    n = math.sqrt(sum(x * x for x in v)) or 1.0
    return array("f", (x / n for x in v))


def dot(a, b) -> float:
    return sum(x * y for x, y in zip(a, b))


def _scores(matrix: array, rows: int, dim: int, q: array) -> array:
    out = array("f", bytes(4 * rows))
    if rows == 0:
        return out
    if _sgemv is not None:
        m_addr = matrix.buffer_info()[0]
        _sgemv(_ROW_MAJOR, _NO_TRANS, rows, dim, 1.0, m_addr, dim, q.buffer_info()[0], 1, 0.0,
               out.buffer_info()[0], 1)
    else:
        for i in range(rows):
            out[i] = dot(memoryview(matrix)[i * dim:(i + 1) * dim], q)
    return out


class VectorIndex:
    """One model's vectors. `keys[i]` is (owner_kind, owner_id) for row i of `matrix`."""

    def __init__(self, model: str):
        self.model = model
        self.dim = 0
        self.keys: list[tuple[str, str]] = []
        self.pos: dict[tuple[str, str], int] = {}
        self.matrix = array("f")
        self.dead = 0  # rows replaced or removed, skipped until the next rebuild

    def __len__(self) -> int:
        return len(self.pos)

    def add(self, kind: str, owner_id: str, vector: array) -> None:
        d = min(SEARCH_DIM, len(vector))
        if not self.dim:
            self.dim = d
        if d != self.dim:
            return
        key = (kind, owner_id)
        if key in self.pos:
            self.dead += 1
            self.keys[self.pos[key]] = ("", "")
        self.pos[key] = len(self.keys)
        self.keys.append(key)
        self.matrix.extend(normalised(vector, d))

    def remove(self, kind: str, owner_id: str) -> None:
        i = self.pos.pop((kind, owner_id), None)
        if i is not None:
            self.keys[i] = ("", "")
            self.dead += 1

    def candidates(self, query: array, limit: int, kinds: set[str] | None = None) -> list[tuple[float, str, str]]:
        if not self.keys:
            return []
        q = normalised(query, self.dim)
        scores = _scores(self.matrix, len(self.keys), self.dim, q)
        keys = self.keys
        pick = ((scores[i], keys[i][0], keys[i][1]) for i in range(len(keys))
                if keys[i][0] and (kinds is None or keys[i][0] in kinds))
        return heapq.nlargest(limit, pick)
