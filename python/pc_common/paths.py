"""Where each app keeps its sockets, logs and data. Mirrors Sources/PCChannel/PCPaths.swift."""
from __future__ import annotations

import os
import stat
from pathlib import Path

APPS = ("iosservice", "istore", "icapture", "iparse", "ibrain", "iconnect")
MAX_SOCKET_PATH = 100


class Paths:
    def __init__(self, home: str | os.PathLike | None = None):
        env = os.environ.get("PC_HOME")
        if home is not None:
            self.base = Path(home)
            self.testing = True
        elif env:
            self.base = Path(env)
            self.testing = True
        else:
            self.base = Path.home() / "Library" / "Application Support" / "PersonalCoach"
            self.testing = False
        self.logs = self.base / "logs" if self.testing else Path.home() / "Library" / "Logs" / "PersonalCoach"
        self.store = self.base / "store"

    @property
    def run(self) -> Path:
        preferred = self.base / "run"
        longest = str(preferred / "iosservice.sock")
        if len(longest.encode()) <= MAX_SOCKET_PATH:
            return preferred
        return Path(f"/tmp/pc-{os.getuid()}")

    def socket(self, app: str) -> Path:
        return self.run / f"{app}.sock"

    def ensure_run_dir(self) -> Path:
        d = self.run
        d.mkdir(parents=True, exist_ok=True)
        st = d.stat()
        if st.st_uid != os.getuid():
            raise PermissionError(f"{d} is not owned by this user")
        if stat.S_IMODE(st.st_mode) != 0o700:
            os.chmod(d, 0o700)
        return d

    def ensure(self, d: Path, mode: int = 0o700) -> Path:
        d.mkdir(parents=True, exist_ok=True)
        os.chmod(d, mode)
        return d
