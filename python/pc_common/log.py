"""One log file per app. Logs never contain transcript, message or screen text: callers log
counts, ids and timings only."""
from __future__ import annotations

import logging
import logging.handlers
import sys

from .paths import Paths


def setup(app: str, paths: Paths, also_stderr: bool = False) -> logging.Logger:
    paths.ensure(paths.logs, 0o700)
    logger = logging.getLogger("pc")
    logger.setLevel(logging.INFO)
    logger.handlers.clear()
    fh = logging.handlers.RotatingFileHandler(paths.logs / f"{app}.log", maxBytes=5_000_000, backupCount=3)
    fmt = logging.Formatter("%(asctime)s %(levelname)s " + app + " %(message)s")
    fh.setFormatter(fmt)
    logger.addHandler(fh)
    if also_stderr:
        sh = logging.StreamHandler(sys.stderr)
        sh.setFormatter(fmt)
        logger.addHandler(sh)
    return logger
