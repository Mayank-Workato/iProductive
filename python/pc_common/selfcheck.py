"""Checks that the runtime has what the apps need, without touching real data.

    pc-python selfcheck     (inside the bundle)
    python -I python/run.py selfcheck
"""
from __future__ import annotations

import json
import os
import shutil
import sys
import tempfile


def run() -> dict:
    out: dict = {"python": sys.version.split()[0], "executable": sys.executable}
    from pysqlite3 import dbapi2 as sqlite

    d = tempfile.mkdtemp(prefix="pcchk")
    try:
        path = os.path.join(d, "t.db")
        key = "x'" + "ab" * 32 + "'"
        db = sqlite.connect(path)
        db.execute("PRAGMA cipher='sqlcipher'")
        db.execute("PRAGMA legacy=4")
        db.execute(f'PRAGMA key="{key}"')
        db.execute("CREATE VIRTUAL TABLE t USING fts5(body)")
        db.execute("INSERT INTO t VALUES ('Grüße aus Zürich, bonjour Paris')")
        db.commit()
        out["sqlite"] = db.execute("SELECT sqlite_version()").fetchone()[0]
        out["fts5"] = db.execute("SELECT count(*) FROM t WHERE t MATCH 'bonjour'").fetchone()[0] == 1
        db.close()
        raw = open(path, "rb").read()
        out["encrypted_on_disk"] = b"SQLite format 3" not in raw and "Zürich".encode() not in raw
        try:
            sqlite.connect(path).execute("SELECT count(*) FROM t").fetchone()
            out["refuses_without_key"] = False
        except sqlite.DatabaseError:
            out["refuses_without_key"] = True
    finally:
        shutil.rmtree(d, ignore_errors=True)

    import cryptography
    from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
    from cryptography.hazmat.primitives.kdf.argon2 import Argon2id

    out["cryptography"] = cryptography.__version__
    k = Argon2id(salt=b"s" * 16, length=32, iterations=1, lanes=1, memory_cost=8 * 1024).derive(b"pw")
    nonce = os.urandom(12)
    out["aes_gcm"] = AESGCM(k).decrypt(nonce, AESGCM(k).encrypt(nonce, b"x", None), None) == b"x"
    a, b = X25519PrivateKey.generate(), X25519PrivateKey.generate()
    out["x25519"] = a.exchange(b.public_key()) == b.exchange(a.public_key())
    out["ok"] = all(out[k] is True for k in ("fts5", "encrypted_on_disk", "refuses_without_key", "aes_gcm", "x25519"))
    return out


def main(argv=None) -> None:
    result = run()
    print(json.dumps(result, indent=2))
    sys.exit(0 if result["ok"] else 1)
