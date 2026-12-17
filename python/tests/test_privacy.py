"""Privacy: redaction rules on everything stored from then on, applying them to stored text only when asked
(it cannot be undone), and the decrypted export."""
from __future__ import annotations

import json
import os
import shutil
import stat
import time
import unittest
import uuid
from pathlib import Path

from istore import privacy
from istore.store import Store, StoreError, StoreLocked
from tests.test_istore import FAST, PASS, ev, seg, tmpdir


def rule(pattern, is_regex=0, replacement=None):
    r = {"id": str(uuid.uuid4()), "pattern": pattern, "is_regex": is_regex, "created_at": time.time()}
    if replacement:
        r["replacement"] = replacement
    return r


class PieceTests(unittest.TestCase):
    def test_check(self):
        privacy.check("Project Falcon", False)
        privacy.check(r"\b\d{3}-\d{2}-\d{4}\b", True)
        for pat, rx in (("", False), ("  ", False), ("x" * 201, False), ("(unclosed", True), (".*", True),
                        ("a?", True)):
            with self.assertRaises(ValueError, msg=pat):
                privacy.check(pat, rx)

    def test_apply(self):
        rules = [privacy.Rule(rule("project falcon")), privacy.Rule(rule(r"\b\d{4}-\d{4}\b", 1, "[card]"))]
        self.assertEqual(privacy.apply(rules, "Project FALCON costs 1234-5678."), "[redacted] costs [card].")
        self.assertEqual(privacy.apply(rules, None), None)
        self.assertEqual(privacy.apply([], "x"), "x")
        # A plain-text rule is literal: dots and brackets are not expressions.
        self.assertEqual(privacy.apply([privacy.Rule(rule("a.b"))], "a.b axb"), "[redacted] axb")


class StoreTests(unittest.TestCase):
    def setUp(self):
        self.dir = tmpdir()
        self.store = Store(self.dir / "store", argon2=FAST)
        self.store.setup(PASS)

    def tearDown(self):
        self.store.close() if hasattr(self.store, "close") else None
        shutil.rmtree(self.dir, ignore_errors=True)

    def test_rules_apply_to_new_text_only_until_asked(self):
        s = self.store
        e = ev(title="Falcon review")
        s.put("event", [e])
        s.put("transcript_segment", [seg(e["id"], 1, "The Falcon budget is 40k.")])
        s.put("redaction", [rule("falcon"), rule(r"\b\d+k\b", 1, "[amount]")])
        s.put("transcript_segment", [seg(e["id"], 5, "Falcon ships in May for 12k.")])
        now = time.time()
        s.put("message", [{"id": "m1", "source": "slack", "external_id": "C1:1", "body": "falcon note",
                           "subject": "About Falcon", "sent_at": now}])
        texts = sorted(r["text"] for r in s.query("transcript_segment", {"event_id": e["id"]}))
        self.assertEqual(texts, ["The Falcon budget is 40k.", "[redacted] ships in May for [amount]."])
        m = s.query("message", {"id": "m1"})[0]
        self.assertEqual((m["subject"], m["body"]), ("About [redacted]", "[redacted] note"))
        self.assertEqual(s.query("event", {"id": e["id"]})[0]["title"], "Falcon review")  # titles are not text

        changed = s.redact_existing()
        self.assertEqual(changed["changed"], {"transcript_segment": 1})
        texts = sorted(r["text"] for r in s.query("transcript_segment", {"event_id": e["id"]}))
        self.assertEqual(texts, ["The [redacted] budget is [amount].", "[redacted] ships in May for [amount]."])
        self.assertEqual([h for h in s.search("falcon") if h.get("kind") == "transcript_segment"], [])
        self.assertEqual(s.redact_existing()["changed"], {})

        # A rule removed: new text is kept as written.
        rid = s.query("redaction", {"pattern": "falcon"})[0]["id"]
        s.delete("redaction", [rid])
        s.put("transcript_segment", [seg(e["id"], 9, "Falcon again")])
        self.assertIn("Falcon again", [r["text"] for r in s.query("transcript_segment", {"event_id": e["id"]})])

    def test_invalid_rule_is_refused(self):
        with self.assertRaises(StoreError):
            self.store.put("redaction", [rule("(oops", 1)])
        with self.assertRaises(StoreError):
            self.store.put("redaction", [rule(".*", 1)])
        self.assertEqual(self.store.query("redaction"), [])

    def test_export(self):
        s = self.store
        e = ev(title="Weekly")
        s.put("event", [e])
        s.put("transcript_segment", [seg(e["id"], 1, "Hello")])
        s.put("source", [{"id": "src1", "kind": "mcp", "name": "Gmail", "created_at": time.time()}])
        s.put("credential", [{"source_id": "src1", "kind": "oauth", "data_json": {"access_token": "secret"},
                              "updated_at": time.time()}])
        with self.assertRaises(StoreError):
            s.export("relative/folder")
        with self.assertRaises(StoreError):
            s.export(str(self.dir / "missing"))
        dest = self.dir / "out"
        dest.mkdir()
        r = s.export(str(dest))
        folder = Path(r["folder"])
        self.assertEqual(stat.S_IMODE(folder.stat().st_mode), 0o700)
        self.assertEqual(r["tables"]["event"], 1)
        self.assertNotIn("credential", r["tables"])
        self.assertNotIn("embedding", r["tables"])
        self.assertFalse((folder / "credential.jsonl").exists())
        lines = (folder / "transcript_segment.jsonl").read_text().splitlines()
        self.assertEqual(json.loads(lines[0])["text"], "Hello")
        self.assertEqual(stat.S_IMODE((folder / "event.jsonl").stat().st_mode), 0o600)
        manifest = json.loads((folder / "manifest.json").read_text())
        self.assertIn("Not encrypted", manifest["note"])
        self.assertNotIn("secret", "".join(p.read_text() for p in folder.iterdir()))
        s.lock()
        with self.assertRaises(StoreLocked):
            s.export(str(dest))


class ServiceTests(unittest.TestCase):
    def test_rewriting_stored_text_needs_confirm(self):
        from pc_common.channel import ChannelError
        from tests.test_iconnect import Home, run

        async def go():
            async with Home() as h:
                await h.st.call("store.put", {"table": "redaction", "rows": [rule("falcon")]})
                with self.assertRaises(ChannelError) as e:
                    await h.st.call("store.redact_existing", {})
                self.assertEqual(e.exception.code, "bad_request")
                with self.assertRaises(ChannelError):
                    await h.st.call("store.redact_existing", {"confirm": "yes"})
                r = await h.st.call("store.redact_existing", {"confirm": True})
                self.assertEqual(r["rules"], 1)
                with self.assertRaises(ChannelError) as e:
                    await h.st.call("store.put", {"table": "redaction", "rows": [rule("(", 1)]})
                self.assertIn("regular expression", e.exception.message)
        run(go())


if __name__ == "__main__":
    unittest.main()
