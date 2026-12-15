"""Screen text for each new (non-duplicate) screenshot, with its language and a translation if needed.

iCapture already reads the text (it uses it to spot repeated slides) and sends it on the screenshot topic;
when it could not, the image is read here through iOSService's OCR.
"""
from __future__ import annotations

import logging
import time
import uuid

from pc_common.channel import ChannelError

from .langid import detect_text

log = logging.getLogger("pc.screen")
NS = uuid.UUID("0b8c7d36-9a0f-4f53-8a4e-5c2d1e7f9a20")


class ScreenText:
    def __init__(self, svc):
        self.svc = svc
        self.count = 0
        self.latencies: list[float] = []

    async def on_screenshot(self, ev: dict) -> dict | None:
        if ev.get("duplicate_of") or not ev.get("media_id"):
            return None
        t0 = time.monotonic()
        text = ev.get("text")
        if text is None:
            text = await self._ocr(ev["media_id"])
        if not text or not text.strip():
            return None
        lang, _ = detect_text(text)
        row = {"id": str(uuid.uuid5(NS, ev["media_id"])), "media_id": ev["media_id"], "event_id": ev.get("event_id"),
               "text": text, "language": lang, "engine": "vision", "created_at": time.time()}
        rows = [("screen_text", row)]
        primary = self.svc.settings.get("primary", "en")
        translated = None
        if lang and lang != primary:
            lines = text.split("\n")
            out = await self.svc.translator.texts(lines, lang, primary)
            if out is not None:
                translated = "\n".join(out)
                rows.append(("translation", {"id": str(uuid.uuid5(NS, row["id"] + ">" + primary)),
                                             "screen_text_id": row["id"], "source_language": lang,
                                             "target_language": primary, "text": translated,
                                             "engine": "apple-translation", "created_at": time.time()}))
        for table, r in rows:
            try:
                await self.svc.store.call("store.put", {"table": table, "rows": [r]}, timeout=30)
            except ChannelError as e:
                log.warning("store %s: %s", table, e.code)
                return None
        self.count += 1
        self.latencies.append(time.monotonic() - t0)
        self.svc.publish("screen_text", {"event_id": row["event_id"], "media_id": row["media_id"], "id": row["id"],
                                         "text": text, "language": lang, "translation": translated})
        return row

    async def _ocr(self, media_id: str) -> str | None:
        try:
            _, image = await self.svc.store.request("media.read", {"id": media_id}, timeout=30)
            r = await self.svc.ios.call("ocr.read", {}, image, timeout=30)
            return "\n".join(l["text"] for l in r.get("lines", []))
        except ChannelError as e:
            log.info("screen text for %s: %s", media_id, e.code)
            return None
