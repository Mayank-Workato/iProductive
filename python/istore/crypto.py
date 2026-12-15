"""Keys and encrypted files for iStore.

Key hierarchy
-------------
- Data key (32 random bytes). Never written in the clear. The database key and the media
  wrapping key are derived from it with HKDF.
- Wrapped twice in keyring.json: by a key from the passphrase (Argon2id) and by the recovery key
  (32 random bytes shown once, as 13 groups of 4 characters).
- Spool key pair (X25519). The public key is in keyring.json in the clear, so data that arrives
  while the store is locked can be sealed to it; the private key is wrapped by the data key.

Media file format (PCM1)
------------------------
header:  b"PCM1" | mode (1) | wrap block | nonce prefix (7)
  mode 1: wrap block = 12-byte nonce + AES-GCM(media wrap key, file key)  (60 bytes)
  mode 2: wrap block = 32-byte ephemeral X25519 public key + 12-byte nonce
          + AES-GCM(key from X25519 with the spool public key, file key)  (92 bytes)
body: 1 MiB chunks, each AES-GCM(file key, nonce = prefix | counter (4) | last (1)),
      header as associated data. Chunks can be read on their own (seeking), and a truncated or
      reordered file fails to decrypt.
"""
from __future__ import annotations

import base64
import hashlib
import json
import os
import secrets
import struct
from dataclasses import dataclass
from pathlib import Path
from typing import BinaryIO, Iterator

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.argon2 import Argon2id
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

KEYRING_VERSION = 1
CHUNK = 1 << 20
MAGIC = b"PCM1"
MODE_DATA_KEY = 1
MODE_SEALED = 2

# Production cost: about 0.5 s and 1 GiB on an M4 Max. Tests pass smaller values.
ARGON2_DEFAULT = {"memory_kib": 1024 * 1024, "iterations": 3, "lanes": 4}


class WrongSecret(Exception):
    """The passphrase or recovery key does not open this keyring."""


class CorruptFile(Exception):
    pass


def hkdf(key: bytes, info: bytes, salt: bytes | None = None, length: int = 32) -> bytes:
    return HKDF(algorithm=hashes.SHA256(), length=length, salt=salt, info=info).derive(key)


def b64(b: bytes) -> str:
    return base64.b64encode(b).decode()


def unb64(s: str) -> bytes:
    return base64.b64decode(s)


# ---------------------------------------------------------------- recovery key

_B32 = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"  # no I, O, 0, 1


def format_recovery_key(raw: bytes) -> str:
    """32 bytes as 52 base-32 characters (256 bits + 4 check bits) in groups of four."""
    n = int.from_bytes(raw, "big") << 4 | (hashlib.sha256(raw).digest()[0] >> 4)
    chars = []
    for _ in range(52):
        chars.append(_B32[n & 31])
        n >>= 5
    s = "".join(reversed(chars))
    return "-".join(s[i:i + 4] for i in range(0, 52, 4))


def parse_recovery_key(text: str) -> bytes:
    s = "".join(c for c in text.upper() if c.isalnum())
    if len(s) != 52 or any(c not in _B32 for c in s):
        raise WrongSecret("a recovery key is 52 letters and digits")
    n = 0
    for c in s:
        n = n << 5 | _B32.index(c)
    raw, check = (n >> 4).to_bytes(32, "big"), n & 15
    if hashlib.sha256(raw).digest()[0] >> 4 != check:
        raise WrongSecret("recovery key has a typo")
    return raw


# ---------------------------------------------------------------- keyring


@dataclass
class Unlocked:
    data_key: bytes
    spool_private: X25519PrivateKey

    @property
    def db_key(self) -> bytes:
        return hkdf(self.data_key, b"pc db v1")

    @property
    def media_key(self) -> bytes:
        return hkdf(self.data_key, b"pc media wrap v1")

    @property
    def meta_key(self) -> bytes:
        return hkdf(self.data_key, b"pc meta v1")


def _passphrase_kek(passphrase: str, salt: bytes, p: dict) -> bytes:
    return Argon2id(salt=salt, length=32, iterations=p["iterations"], lanes=p["lanes"],
                    memory_cost=p["memory_kib"]).derive(passphrase.encode("utf-8"))


def _recovery_kek(raw: bytes) -> bytes:
    return hkdf(raw, b"pc recovery v1")


def _wrap(kek: bytes, secret: bytes, aad: bytes) -> dict:
    nonce = os.urandom(12)
    return {"nonce": b64(nonce), "ct": b64(AESGCM(kek).encrypt(nonce, secret, aad))}


def _unwrap(kek: bytes, w: dict, aad: bytes) -> bytes:
    try:
        return AESGCM(kek).decrypt(unb64(w["nonce"]), unb64(w["ct"]), aad)
    except InvalidTag:
        raise WrongSecret("wrong passphrase or recovery key") from None


class Keyring:
    """keyring.json: wrapped data key, spool keys. Safe to copy; useless without a secret."""

    def __init__(self, path: Path):
        self.path = path
        self.doc: dict = json.loads(path.read_text()) if path.exists() else {}

    @property
    def exists(self) -> bool:
        return bool(self.doc)

    @property
    def spool_public(self) -> X25519PublicKey:
        return X25519PublicKey.from_public_bytes(unb64(self.doc["spool_public"]))

    def _save(self) -> None:
        tmp = self.path.with_suffix(".tmp")
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            json.dump(self.doc, f, indent=1)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, self.path)

    def create(self, passphrase: str, argon2: dict | None = None) -> tuple[Unlocked, str]:
        """New data key. Returns the unlocked keys and the recovery key to show once."""
        if self.exists:
            raise RuntimeError("keyring already exists")
        data_key = secrets.token_bytes(32)
        recovery = secrets.token_bytes(32)
        spool = X25519PrivateKey.generate()
        spool_pub = spool.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
        spool_priv = spool.private_bytes(serialization.Encoding.Raw, serialization.PrivateFormat.Raw,
                                         serialization.NoEncryption())
        params = dict(argon2 or ARGON2_DEFAULT)
        salt = os.urandom(16)
        self.doc = {
            "version": KEYRING_VERSION,
            "data_key_id": hashlib.sha256(b"id" + data_key).hexdigest()[:16],
            "passphrase": {"kdf": "argon2id", "salt": b64(salt), **params,
                           **_wrap(_passphrase_kek(passphrase, salt, params), data_key, b"passphrase")},
            "recovery": _wrap(_recovery_kek(recovery), data_key, b"recovery"),
            "spool_public": b64(spool_pub),
            "spool_private": _wrap(hkdf(data_key, b"pc spool wrap v1"), spool_priv, b"spool"),
        }
        self._save()
        return self._open(data_key), format_recovery_key(recovery)

    def _open(self, data_key: bytes) -> Unlocked:
        if hashlib.sha256(b"id" + data_key).hexdigest()[:16] != self.doc["data_key_id"]:
            raise WrongSecret("key does not match this store")
        priv = _unwrap(hkdf(data_key, b"pc spool wrap v1"), self.doc["spool_private"], b"spool")
        return Unlocked(data_key, X25519PrivateKey.from_private_bytes(priv))

    def unlock_passphrase(self, passphrase: str) -> Unlocked:
        p = self.doc["passphrase"]
        kek = _passphrase_kek(passphrase, unb64(p["salt"]), p)
        return self._open(_unwrap(kek, p, b"passphrase"))

    def unlock_recovery(self, recovery_text: str) -> Unlocked:
        raw = parse_recovery_key(recovery_text)
        return self._open(_unwrap(_recovery_kek(raw), self.doc["recovery"], b"recovery"))

    def set_passphrase(self, keys: Unlocked, passphrase: str, argon2: dict | None = None) -> None:
        params = dict(argon2 or {k: self.doc["passphrase"][k] for k in ("memory_kib", "iterations", "lanes")})
        salt = os.urandom(16)
        self.doc["passphrase"] = {"kdf": "argon2id", "salt": b64(salt), **params,
                                  **_wrap(_passphrase_kek(passphrase, salt, params), keys.data_key, b"passphrase")}
        self._save()

    def new_recovery_key(self, keys: Unlocked) -> str:
        recovery = secrets.token_bytes(32)
        self.doc["recovery"] = _wrap(_recovery_kek(recovery), keys.data_key, b"recovery")
        self._save()
        return format_recovery_key(recovery)


# ---------------------------------------------------------------- sealing (writes while locked)


def _raw_pub(k: X25519PublicKey) -> bytes:
    return k.public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)


def seal(public: X25519PublicKey, plaintext: bytes, aad: bytes = b"") -> bytes:
    eph = X25519PrivateKey.generate()
    eph_pub = _raw_pub(eph.public_key())
    key = hkdf(eph.exchange(public), b"pc seal v1", salt=eph_pub + _raw_pub(public))
    nonce = os.urandom(12)
    return eph_pub + nonce + AESGCM(key).encrypt(nonce, plaintext, aad)


def unseal(private: X25519PrivateKey, sealed: bytes, aad: bytes = b"") -> bytes:
    eph_pub, nonce, ct = sealed[:32], sealed[32:44], sealed[44:]
    own_pub = _raw_pub(private.public_key())
    key = hkdf(private.exchange(X25519PublicKey.from_public_bytes(eph_pub)), b"pc seal v1", salt=eph_pub + own_pub)
    try:
        return AESGCM(key).decrypt(nonce, ct, aad)
    except InvalidTag:
        raise CorruptFile("sealed record does not decrypt") from None


# ---------------------------------------------------------------- media files


class MediaWriter:
    """Streams plaintext into a PCM1 file. Use as a context manager or call close()."""

    def __init__(self, path: Path, *, media_key: bytes | None = None, spool_public: X25519PublicKey | None = None):
        file_key = secrets.token_bytes(32)
        if media_key is not None:
            nonce = os.urandom(12)
            wrap = bytes([MODE_DATA_KEY]) + nonce + AESGCM(media_key).encrypt(nonce, file_key, MAGIC)
        elif spool_public is not None:
            wrap = bytes([MODE_SEALED]) + seal(spool_public, file_key, MAGIC)
        else:
            raise ValueError("need media_key or spool_public")
        self.header = MAGIC + wrap + os.urandom(7)
        self._aead = AESGCM(file_key)
        self._prefix = self.header[-7:]
        self._tmp = path.with_name(path.name + ".part")
        self._path = path
        fd = os.open(self._tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        self._f: BinaryIO = os.fdopen(fd, "wb")
        self._f.write(self.header)
        self._buf = bytearray()
        self._counter = 0
        self.size = 0
        self._sha = hashlib.sha256()

    def write(self, data: bytes) -> None:
        self._buf += data
        self.size += len(data)
        self._sha.update(data)
        while len(self._buf) > CHUNK:
            self._emit(bytes(self._buf[:CHUNK]), last=False)
            del self._buf[:CHUNK]

    def _emit(self, chunk: bytes, last: bool) -> None:
        nonce = self._prefix + struct.pack(">I", self._counter) + (b"\x01" if last else b"\x00")
        self._f.write(self._aead.encrypt(nonce, chunk, self.header))
        self._counter += 1

    def close(self) -> str:
        """Finishes the file and returns the plaintext SHA-256."""
        self._emit(bytes(self._buf), last=True)
        self._buf.clear()
        self._f.flush()
        os.fsync(self._f.fileno())
        self._f.close()
        os.replace(self._tmp, self._path)
        return self._sha.hexdigest()

    def abort(self) -> None:
        self._f.close()
        self._tmp.unlink(missing_ok=True)

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, tb):
        if exc_type:
            self.abort()
        else:
            self.close()


class MediaReader:
    def __init__(self, path: Path, keys: Unlocked):
        self._f = open(path, "rb")
        head = self._f.read(5)
        if head[:4] != MAGIC:
            raise CorruptFile(f"{path.name}: not a PCM1 file")
        mode = head[4]
        if mode == MODE_DATA_KEY:
            wrap = self._f.read(12 + 48)
            try:
                file_key = AESGCM(keys.media_key).decrypt(wrap[:12], wrap[12:], MAGIC)
            except InvalidTag:
                raise CorruptFile(f"{path.name}: wrong key") from None
        elif mode == MODE_SEALED:
            wrap = self._f.read(32 + 12 + 48)
            file_key = unseal(keys.spool_private, wrap, MAGIC)
        else:
            raise CorruptFile(f"{path.name}: unknown mode {mode}")
        prefix = self._f.read(7)
        self.header = head + wrap + prefix
        self._prefix = prefix
        self._aead = AESGCM(file_key)
        self._body = len(self.header)
        total = os.fstat(self._f.fileno()).st_size - self._body
        self._chunks = max(1, -(-total // (CHUNK + 16)))
        last_ct = total - (self._chunks - 1) * (CHUNK + 16)
        self.size = (self._chunks - 1) * CHUNK + last_ct - 16

    def _chunk(self, i: int) -> bytes:
        self._f.seek(self._body + i * (CHUNK + 16))
        ct = self._f.read(CHUNK + 16)
        last = i == self._chunks - 1
        nonce = self._prefix + struct.pack(">I", i) + (b"\x01" if last else b"\x00")
        try:
            return self._aead.decrypt(nonce, ct, self.header)
        except InvalidTag:
            raise CorruptFile(f"chunk {i} does not decrypt") from None

    def read(self, offset: int = 0, length: int | None = None) -> bytes:
        end = self.size if length is None else min(self.size, offset + length)
        out = bytearray()
        i = offset // CHUNK
        while offset < end:
            data = self._chunk(i)
            start = offset - i * CHUNK
            take = data[start:start + (end - offset)]
            out += take
            offset += len(take)
            i += 1
        return bytes(out)

    def chunks(self) -> Iterator[bytes]:
        for i in range(self._chunks):
            yield self._chunk(i)

    def verify(self) -> str:
        sha = hashlib.sha256()
        for c in self.chunks():
            sha.update(c)
        return sha.hexdigest()

    def close(self) -> None:
        self._f.close()

    def __enter__(self):
        return self

    def __exit__(self, *a):
        self.close()


def encrypt_blob(key: bytes, plaintext: bytes, aad: bytes) -> bytes:
    nonce = os.urandom(12)
    return nonce + AESGCM(key).encrypt(nonce, plaintext, aad)


def decrypt_blob(key: bytes, blob: bytes, aad: bytes) -> bytes:
    try:
        return AESGCM(key).decrypt(blob[:12], blob[12:], aad)
    except InvalidTag:
        raise CorruptFile("blob does not decrypt") from None
