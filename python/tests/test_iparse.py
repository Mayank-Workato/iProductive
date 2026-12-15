"""iParse: ports of the streaming tests (ring, glossary, guard, trimmer, echo filter, hybrid transcriber), language
detection, translation pace, after-call windows, and a whole call with a stand-in iOSService and Whisper."""
from __future__ import annotations

import asyncio
import json
import struct
import tempfile
import time
import unittest
import uuid
from array import array
from pathlib import Path

from iparse import text as T
from iparse.aftercall import plan_windows, split_adts
from iparse.hybrid import EchoFilter, HybridTranscriber, Segment
from iparse.langid import detect_text, locale_for
from iparse.ring import AudioRing
from iparse.translate import SegmentTranslations, Translator
from iparse.whisper import pick_language, wav_f32
from pc_common.channel import ChannelError, Client, Server
from pc_common.paths import Paths

RATE = 16_000


def samples(n: int, value: float = 0.0) -> array:
    return array("f", [value]) * n


class RingTests(unittest.TestCase):
    def test_slice_returns_the_requested_range(self):
        ring = AudioRing(10)
        ring.append(array("f", range(32_000)))
        s = ring.slice(0.5, 1.0)
        self.assertEqual(len(s), 8_000)
        self.assertEqual(s[0], 8_000)
        self.assertEqual(ring.total_seconds, 2.0)

    def test_old_audio_dropped_but_times_stay_absolute(self):
        ring = AudioRing(2)
        for _ in range(10):
            ring.append(samples(RATE, 1))
        self.assertEqual(ring.total_seconds, 10.0)
        self.assertIsNone(ring.slice(0, 1))
        self.assertIsNotNone(ring.slice(9, 10))
        self.assertLessEqual(len(ring.slice(0, 10)), 2 * RATE + 4_000)

    def test_empty_and_inverted_ranges_are_none(self):
        ring = AudioRing(5)
        ring.append(samples(RATE))
        self.assertIsNone(ring.slice(2, 3))
        self.assertIsNone(ring.slice(0.8, 0.2))

    def test_dropped_chunk_leaves_silence_and_repeats_are_ignored(self):
        ring = AudioRing(10)
        ring.append(samples(1600, 1.0).tobytes(), index=0)
        ring.append(samples(1600, 3.0).tobytes(), index=3200)      # chunk 1600..3200 was lost
        ring.append(samples(1600, 9.0).tobytes(), index=3200)      # the same chunk again
        self.assertEqual(ring.end, 4800)
        s = ring.slice(0, 0.3)
        self.assertEqual((s[0], s[2000], s[4000]), (1.0, 0.0, 3.0))

    def test_joining_mid_track_starts_at_the_chunk_index(self):
        ring = AudioRing(10)
        ring.append(samples(1600, 2.0), index=160_000)               # 10 s into the track
        self.assertIsNone(ring.slice(0, 9.9))
        self.assertEqual(len(ring.slice(10.0, 10.1)), 1600)


class TextTests(unittest.TestCase):
    def test_glossary_ignores_comments_blanks_and_duplicates(self):
        g = T.Glossary.from_text("Workato\n# customers\n\n  NetSuite \nworkato\nPriya")
        self.assertEqual(g.terms, ["Workato", "NetSuite", "Priya"])

    def test_glossary_prompt_is_capped_and_keeps_the_first_terms(self):
        g = T.Glossary([f"Term{i}" for i in range(200)])
        p = g.whisper_prompt(50)
        self.assertLessEqual(len(p), 50)
        self.assertTrue(p.startswith("Term0, Term1"))
        self.assertEqual(T.Glossary().whisper_prompt(), "")

    def test_glossary_per_language_files(self):
        d = Path(tempfile.mkdtemp())
        (d / "glossary.txt").write_text("Workato\n")
        (d / "glossary-fr.txt").write_text("Société Générale\n")
        g = T.Glossary.load(d / "glossary.txt", d / "glossary-fr.txt", d / "missing.txt")
        self.assertEqual(g.terms, ["Workato", "Société Générale"])

    def test_guard_accepts_a_normal_refinement(self):
        self.assertEqual(T.choose("send the order form by friday", "Send the order form by Friday."),
                         ("Send the order form by Friday.", True))

    def test_guard_rejects_empty_tags_and_wild_length(self):
        live = "hello there everyone today"
        for bad in ["  ", "[BLANK_AUDIO]", "(music)", "♪ la la ♪", "thanks for watching " * 10]:
            self.assertFalse(T.choose(live, bad)[1], bad)
        self.assertEqual(T.choose(live, "thanks for watching " * 10)[0], live)

    def test_guard_short_segments_tolerate_more(self):
        self.assertTrue(T.choose("okay", "Okay, sure.")[1])

    def test_guard_other_language_skips_the_length_check(self):
        self.assertEqual(T.choose("bone sewer a too", "Bonjour à tous, merci d'être venus aujourd'hui.",
                                  same_language=False)[1], True)
        self.assertFalse(T.choose("bone sewer", "[Musique]", same_language=False)[1])

    def test_trimmer_drops_words_repeated_from_the_previous_line(self):
        self.assertEqual(T.trim_leading("Absolutely. I will draft an agenda", "maybe 45 minutes. Absolutely"),
                         "I will draft an agenda")
        self.assertEqual(T.trim_leading("the open items", "walk through the open"), "items")

    def test_trimmer_keeps_words_the_live_text_also_starts_with(self):
        self.assertEqual(T.trim_leading("Right, thanks again", "Exactly right.", "Right, thanks again"),
                         "Right, thanks again")
        self.assertEqual(T.trim_leading("Absolutely I will draft", "in December Absolutely", "I will draft"),
                         "I will draft")

    def test_trimmer_leaves_unrelated_text_alone(self):
        self.assertEqual(T.trim_leading("Next topic please", "That was it"), "Next topic please")
        self.assertEqual(T.trim_leading("Okay", "Okay"), "Okay")
        self.assertEqual(T.trim_leading("Hello there", None), "Hello there")

    def test_words_keep_accents(self):
        self.assertEqual(T.words("Die Integration läuft, n'est-ce pas?"), ["die", "integration", "läuft", "n'est", "ce", "pas"])


class LanguageTests(unittest.TestCase):
    def test_text_detection(self):
        self.assertEqual(detect_text("Quarterly renewal plan for the customer and the open items")[0], "en")
        self.assertEqual(detect_text("Les objectifs du trimestre sont ambitieux et nous devons avancer")[0], "fr")
        self.assertEqual(detect_text("Die Integration läuft seit Montag stabil und wir sind zufrieden")[0], "de")
        self.assertEqual(detect_text("")[0], None)
        self.assertEqual(detect_text("ACME Q3 2026")[0], None)

    def test_whisper_language_is_limited_to_three(self):
        self.assertEqual(pick_language({"detected_language": "french", "detected_language_probability": 0.9}),
                         ("fr", 0.9))
        self.assertEqual(pick_language({"detected_language": "dutch", "detected_language_probability": 0.6,
                                        "language_probabilities": {"nl": 0.6, "de": 0.3, "en": 0.1}}), ("de", 0.3))
        self.assertEqual(pick_language({"detected_language": "dutch"}), (None, 0.0))

    def test_locales(self):
        self.assertEqual(locale_for("fr"), "fr-FR")
        self.assertEqual(locale_for("en", {"en": "en-GB"}), "en-GB")

    def test_float_wav_header(self):
        w = wav_f32(array("f", [0, 0.5, -0.5, 1]))
        self.assertEqual(len(w), 44 + 16)
        self.assertEqual(w[:4], b"RIFF")
        self.assertEqual(struct.unpack("<HHI", w[20:28]), (3, 1, 16_000))


def seg(speaker, text, start, end, final=True, sid=None):
    return Segment(sid or str(uuid.uuid4()), "mic" if speaker == "You" else "system", speaker, start, end, text,
                   "final" if final else "partial", "en", "apple", "en-US", time.time(), 0)


class EchoTests(unittest.TestCase):
    def test_you_line_repeating_a_them_line_is_withdrawn(self):
        out = []
        f = EchoFilter(out.append)
        f.handle(seg("Them", "Priya, can you send the updated order form to procurement by Friday?", 16.7, 20.9))
        echo = seg("You", "Priya can you send the updated order form to procurement by Friday the 14th", 16.5, 21.0)
        f.handle(echo)
        self.assertEqual(len(out), 2)
        self.assertEqual((out[1].id, out[1].text, out[1].final), (echo.id, "", True))

    def test_echo_finished_first_is_withdrawn_when_the_them_line_arrives(self):
        out = []
        f = EchoFilter(out.append)
        echo = seg("You", "we need to move the sales force to NetSuite recipes into production", 29.3, 34.0)
        f.handle(echo)
        f.handle(seg("Them", "We need to move the Salesforce to NetSuite recipes into production before quarter end.",
                     29.5, 34.5))
        self.assertEqual((out[-1].id, out[-1].text), (echo.id, ""))
        f.handle(seg("You", "we need to move the sales force", 29.3, 34.0, sid=echo.id))
        self.assertEqual(out[-1].text, "")

    def test_different_far_apart_and_partial_lines_pass(self):
        out = []
        f = EchoFilter(out.append)
        f.handle(seg("Them", "Can you send the order form by Friday?", 10, 13))
        f.handle(seg("You", "Sure, I will send it by end of day Thursday.", 13.5, 16))
        f.handle(seg("You", "Can you send the order form by Friday?", 40, 43))
        f.handle(seg("You", "can you send the order", 10.2, 12, final=False))
        self.assertTrue(all(s.text for s in out))
        self.assertEqual(len(out), 4)

    def test_one_word_lines_only_match_when_identical_and_simultaneous(self):
        out = []
        f = EchoFilter(out.append)
        f.handle(seg("Them", "Great.", 15.6, 16.0))
        f.handle(seg("You", "Great.", 15.5, 16.1))
        f.handle(seg("You", "Perfect.", 15.7, 16.2))
        self.assertEqual(out[1].text, "")
        self.assertEqual(out[2].text, "Perfect.")

    def test_french_echo_is_found(self):
        out = []
        f = EchoFilter(out.append)
        f.handle(seg("Them", "Nous devons finaliser le contrat avant vendredi.", 5, 8))
        f.handle(seg("You", "nous devons finaliser le contrat avant vendredi", 5.2, 8.3))
        self.assertEqual(out[-1].text, "")


class FakeWhisper:
    """Answers by the audio's marker value: each test line's audio is a constant, the line's marker."""

    def __init__(self, answers=None, fail=False, available=True, delay=0.0):
        self.answers = answers or {}
        self.fail, self._available, self.delay = fail, available, delay
        self.calls: list[tuple[int, str, str]] = []
        self.error, self.decodes, self.decode_seconds = None, 0, 0.0

    def stop(self):
        self._available = False

    @property
    def available(self):
        return self._available

    async def transcribe(self, audio, prompt="", language="auto", live=True, timeout=30):
        self.calls.append((len(audio), prompt, language))
        if self.delay:
            await asyncio.sleep(self.delay)
        if self.fail:
            raise RuntimeError("boom")
        marker = round(audio[len(audio) // 2], 2) if len(audio) else 0
        a = self.answers.get(marker, {"text": "", "language": "en", "probability": 0.99})
        if callable(a):
            a = a(language)
        lang = a.get("language", "en") if language == "auto" else language
        return {"text": a["text"], "language": lang, "probability": a.get("probability", 0.99),
                "segments": a.get("segments", [{"start": 0.0, "end": 1.0, "text": a["text"]}]), "seconds": 0.01}


def hybrid(whisper=None, answers=None, call_start_ms=None, **kw):
    out: list[Segment] = []
    ring = AudioRing(120)
    h = HybridTranscriber("mic", "You", ring, whisper, lambda lang: T.Glossary(["Workato", "ACME"]), out.append,
                          call_start_ms, **kw)
    return h, ring, out


def line(ring, start, end, marker):
    ring.append(samples(int((end - start) * RATE), marker), index=int(start * RATE))


def ev(text, start, end, final, locale="en-US", track_start_ms=None):
    e = {"track": "mic", "text": text, "start": start, "end": end, "final": final, "locale": locale}
    if track_start_ms:
        e["track_start_ms"] = track_start_ms
    return e


class HybridTests(unittest.TestCase):
    def run_async(self, coro):
        return asyncio.run(coro)

    def test_partials_share_one_id_and_are_not_final(self):
        h, _, out = hybrid()
        h.handle(ev("send the", 0, 1, False))
        h.handle(ev("send the order form", 0, 2, False))
        self.assertEqual(len(out), 2)
        self.assertEqual(out[0].id, out[1].id)
        self.assertEqual([s.stage for s in out], ["partial", "partial"])
        self.assertEqual((out[1].text, out[1].speaker), ("send the order form", "You"))

    def test_without_whisper_the_live_final_is_final(self):
        h, _, out = hybrid()
        h.handle(ev("send the", 0, 1, False))
        h.handle(ev("Send the order form.", 0, 2, True))
        self.assertEqual(out[-1].stage, "final")
        self.assertEqual(out[-1].engine, "apple")
        h.handle(ev("next", 2, 3, False))
        self.assertNotEqual(out[-1].id, out[0].id)

    def test_refined_text_replaces_the_live_text_under_the_same_id(self):
        async def go():
            w = FakeWhisper({0.1: {"text": "Send the order form to ACME.", "language": "en"}})
            h, ring, out = hybrid(w)
            line(ring, 0, 2.5, 0.1)
            h.handle(ev("send the order form to acne", 0, 2.5, True))
            await h.finish()
            return out, w
        out, w = self.run_async(go())
        self.assertEqual([s.stage for s in out], ["live_final", "final"])
        self.assertEqual(out[0].id, out[1].id)
        self.assertEqual(out[1].text, "Send the order form to ACME.")
        self.assertEqual((out[1].engine, out[1].language), ("whisper", "en"))
        self.assertIn("Workato, ACME", w.calls[0][1])
        self.assertEqual(w.calls[0][0], int(2.5 * RATE))      # padding clamped to the audio the ring holds

    def test_whisper_error_or_hallucination_keeps_the_live_text(self):
        async def go(w):
            h, ring, out = hybrid(w)
            line(ring, 0, 2, 0.1)
            h.handle(ev("hello there everyone today", 0, 2, True))
            await h.finish()
            return out
        out = self.run_async(go(FakeWhisper(fail=True)))
        self.assertEqual((out[-1].stage, out[-1].text, out[-1].engine), ("final", "hello there everyone today", "apple"))
        out = self.run_async(go(FakeWhisper({0.1: {"text": "thanks for watching " * 10}})))
        self.assertEqual(out[-1].text, "hello there everyone today")

    def test_short_lines_and_unavailable_whisper_skip_refinement(self):
        async def go(w, end):
            h, ring, out = hybrid(w)
            line(ring, 0, end, 0.1)
            h.handle(ev("okay", 0, end, True))
            await h.finish()
            return out
        w = FakeWhisper({0.1: {"text": "Okay."}})
        out = self.run_async(go(w, 0.4))
        self.assertEqual([s.stage for s in out], ["final"])
        self.assertEqual(w.calls, [])
        out = self.run_async(go(FakeWhisper(available=False), 2))
        self.assertEqual([s.stage for s in out], ["final"])

    def test_refinement_past_its_deadline_is_skipped(self):
        async def go():
            w = FakeWhisper({0.1: {"text": "First line here."}, 0.2: {"text": "Second line here."}}, delay=0.2)
            h, ring, out = hybrid(w)
            h.refine_deadline = 0.1
            line(ring, 0, 2, 0.1)
            line(ring, 2, 4, 0.2)
            h.handle(ev("first line here", 0, 2, True))
            h.handle(ev("second line here", 2, 4, True))
            await h.finish()
            return out, h
        out, h = self.run_async(go())
        finals = [s for s in out if s.final]
        self.assertEqual([s.text for s in finals], ["First line here.", "second line here"])
        self.assertEqual(h.counts["skipped"], 1)

    def test_refinements_run_in_order_with_previous_text_and_overlap_trimmed(self):
        async def go():
            w = FakeWhisper({0.1: {"text": "We can meet for maybe 45 minutes. Absolutely"},
                             0.2: {"text": "Absolutely. I will draft an agenda."}})
            h, ring, out = hybrid(w)
            line(ring, 0, 3, 0.1)
            line(ring, 3, 6, 0.2)
            h.handle(ev("we can meet for maybe 45 minutes absolutely", 0, 3, True))
            h.handle(ev("I will draft an agenda", 3, 6, True))
            await h.finish()
            return out, w
        out, w = self.run_async(go())
        finals = [s.text for s in out if s.final]
        self.assertEqual(finals, ["We can meet for maybe 45 minutes. Absolutely", "I will draft an agenda."])
        self.assertIn("45 minutes. Absolutely", w.calls[1][1])

    def test_context_follows_order_when_a_short_final_skips_refinement(self):
        async def go():
            w = FakeWhisper({0.1: {"text": "First long line."}, 0.3: {"text": "Third long line."}}, delay=0.05)
            h, ring, out = hybrid(w)
            line(ring, 0, 2, 0.1)
            line(ring, 2, 2.3, 0.2)
            line(ring, 2.3, 4.3, 0.3)
            h.handle(ev("first long line", 0, 2, True))
            h.handle(ev("Okay.", 2, 2.3, True))
            h.handle(ev("third long line", 2.3, 4.3, True))
            await h.finish()
            return w
        w = self.run_async(go())
        self.assertTrue(w.calls[1][1].endswith("Okay."), w.calls[1][1])

    def test_empty_final_finalizes_the_open_line_and_finish_does_too(self):
        h, _, out = hybrid()
        h.handle(ev("", 0, 1, False))
        self.assertEqual(out, [])
        h.handle(ev("send the order", 0, 1.5, False))
        h.handle(ev("", 0, 1.5, True))
        self.assertEqual((out[-1].stage, out[-1].text), ("final", "send the order"))
        h.handle(ev("left open", 2, 3, False))
        asyncio.run(h.finish())
        self.assertEqual((out[-1].stage, out[-1].text), ("final", "left open"))

    def test_call_offset_shifts_times_but_not_the_audio_slice(self):
        async def go():
            w = FakeWhisper({0.1: {"text": "Hello there everyone."}})
            h, ring, out = hybrid(w, call_start_ms=1_000_000)
            line(ring, 10, 12, 0.1)
            h.handle(ev("hello there everyone", 10, 12, True, track_start_ms=1_002_500))
            await h.finish()
            return out
        out = self.run_async(go())
        self.assertAlmostEqual(out[-1].start, 12.5)
        self.assertEqual(out[-1].text, "Hello there everyone.")
        self.assertEqual(out[-1].wall_ms, 1_012_500)

    def test_another_language_is_accepted_when_whisper_is_sure(self):
        async def go():
            langs = []
            w = FakeWhisper({0.1: {"text": "Bonjour à tous, merci d'être là.", "language": "fr", "probability": 0.97}})
            h, ring, out = hybrid(w, on_language=lambda *a: langs.append(a[1]))
            line(ring, 0, 2.5, 0.1)
            h.handle(ev("bone jaw a two mercy", 0, 2.5, True))
            await h.finish()
            return out, langs, w
        out, langs, w = self.run_async(go())
        self.assertEqual((out[-1].text, out[-1].language, out[-1].engine), ("Bonjour à tous, merci d'être là.", "fr", "whisper"))
        self.assertEqual(langs, ["fr"])
        self.assertEqual(len(w.calls), 1)

    def test_another_language_after_a_line_is_decoded_again_without_the_previous_line(self):
        # With the previous English line in the prompt Whisper translates a French line into English.
        async def go():
            w = FakeWhisper({0.1: {"text": "Thanks for joining."},
                             0.2: lambda lang: {"text": "Bonjour à tous." if lang == "fr" else "Hello everyone.",
                                                "language": "fr", "probability": 0.98}})
            h, ring, out = hybrid(w)
            line(ring, 0, 2, 0.1)
            line(ring, 2, 4.5, 0.2)
            h.handle(ev("thanks for joining", 0, 2, True))
            h.handle(ev("bone jaw a two", 2, 4.5, True))
            await h.finish()
            return out, w
        out, w = self.run_async(go())
        self.assertEqual([c[2] for c in w.calls], ["auto", "auto", "fr"])
        self.assertIn("Thanks for joining", w.calls[1][1])
        self.assertNotIn("Thanks for joining", w.calls[2][1])
        self.assertEqual((out[-1].text, out[-1].language), ("Bonjour à tous.", "fr"))

    def test_an_unsure_other_language_is_decoded_as_the_engine_language(self):
        async def go():
            w = FakeWhisper({0.1: lambda lang: {"text": "Okay sure." if lang == "en" else "Ok sûr.",
                                                "language": "fr", "probability": 0.4}})
            h, ring, out = hybrid(w)
            line(ring, 0, 2, 0.1)
            h.handle(ev("okay sure", 0, 2, True))
            await h.finish()
            return out, w
        out, w = self.run_async(go())
        self.assertEqual([c[2] for c in w.calls], ["auto", "en"])
        self.assertEqual((out[-1].text, out[-1].language), ("Okay sure.", "en"))


class FakeIOSCalls:
    def __init__(self, missing=()):
        self.calls = []
        self.missing = set(missing)

    async def call(self, method, body=None, payload=b"", timeout=10):
        self.calls.append((method, body))
        if method == "translate":
            if (body["source"], body["target"]) in self.missing:
                raise ChannelError("not_installed", "no")
            return {"texts": [f"[{body['target']}] {t}" for t in body["texts"]]}
        return {}


class TranslationTests(unittest.TestCase):
    def setUp(self):
        self.published, self.notices, self.stored = [], [], []

    def make(self, missing=()):
        ios = FakeIOSCalls(missing)
        settings = {"primary": "en", "mirror": True}
        tr = Translator(ios, settings, lambda t, b: self.published.append((t, b)),
                        lambda c, m: self.notices.append(c))

        async def put(table, rows):
            self.stored.extend((table, r) for r in rows)
        return ios, SegmentTranslations(tr, "ev", put, settings)

    def fr(self, stage, text="Nous devons finaliser le contrat.", sid="s1", speaker="Them", engine="apple"):
        return Segment(sid, "system", speaker, 0, 2, text, stage, "fr", engine, "fr-FR", 0, 0)

    def test_french_line_translated_at_live_final_and_stored_once_final(self):
        async def go():
            ios, st = self.make()
            st.on_segment(self.fr("live_final"))
            await st.drain()
            st.on_segment(self.fr("final", engine="whisper"))
            await st.drain()
            return ios
        ios = asyncio.run(go())
        self.assertEqual([c[0] for c in ios.calls], ["translate"])        # cached: one request
        self.assertEqual([(b["stage"], b["final"]) for t, b in self.published], [("live_final", False), ("final", True)])
        self.assertEqual([(t, r["text"]) for t, r in self.stored], [("translation", "[en] Nous devons finaliser le contrat.")])

    def test_warm_up_loads_each_call_pair_and_notes_missing_ones_once(self):
        async def go():
            ios, st = self.make(missing={("de", "en")})
            await st.tr.warm(st.tr.call_pairs())
            await st.tr.warm(st.tr.call_pairs())            # next call: iOSService asked again, not this cache
            return ios
        ios = asyncio.run(go())
        pairs = [(b["source"], b["target"]) for m, b in ios.calls if m == "translate"]
        self.assertEqual(sorted(set(pairs)), [("de", "en"), ("en", "de"), ("en", "fr"), ("fr", "en")])
        self.assertEqual(pairs.count(("fr", "en")), 2)
        self.assertEqual(pairs.count(("de", "en")), 1)             # known missing: not asked again
        self.assertEqual(self.notices, ["translation_missing"])

    def test_revised_text_is_translated_again(self):
        async def go():
            ios, st = self.make()
            st.on_segment(self.fr("live_final", "nous devons finaliser"))
            await st.drain()
            st.on_segment(self.fr("final", "Nous devons finaliser le contrat."))
            await st.drain()
        asyncio.run(go())
        self.assertEqual([b["text"] for t, b in self.published],
                         ["[en] nous devons finaliser", "[en] Nous devons finaliser le contrat."])

    def test_mirror_translates_your_lines_into_the_meeting_language(self):
        async def go():
            ios, st = self.make()
            en = Segment("me", "mic", "You", 0, 1, "We can sign on Friday.", "final", "en", "whisper", "en-US", 0, 0)
            st.on_segment(en)                                   # no meeting language yet
            st.on_segment(self.fr("final", "Un.", sid="a"))
            st.on_segment(self.fr("final", "Deux.", sid="b"))
            st.on_segment(Segment("me2", "mic", "You", 2, 3, "Great.", "final", "en", "whisper", "en-US", 0, 0))
            await st.drain()
        asyncio.run(go())
        targets = sorted((b["segment_id"], b["target"]) for t, b in self.published)
        self.assertEqual(targets, [("a", "en"), ("b", "en"), ("me2", "fr")])

    def test_long_partials_get_a_provisional_translation_at_a_limited_pace(self):
        async def go():
            ios, st = self.make()
            long = "nous devons finaliser le contrat avant vendredi pour que le client puisse signer la semaine prochaine"
            st.on_segment(self.fr("partial", "nous devons"))
            st.on_segment(self.fr("partial", long))
            st.on_segment(self.fr("partial", long + " sans"))
            await st.drain()
        asyncio.run(go())
        self.assertEqual(len(self.published), 1)

    def test_withdrawn_line_drops_its_pending_translation(self):
        async def go():
            ios, st = self.make()
            st.on_segment(self.fr("live_final"))
            st.on_segment(self.fr("final", text=""))
            await st.drain()
        asyncio.run(go())
        self.assertEqual(self.published, [])

    def test_missing_language_pair_is_reported_once(self):
        async def go():
            ios, st = self.make(missing={("fr", "en")})
            st.on_segment(self.fr("live_final", sid="a"))
            await st.drain()
            st.on_segment(self.fr("live_final", sid="b"))
            await st.drain()
            return ios
        ios = asyncio.run(go())
        self.assertEqual(self.notices, ["translation_missing"])
        self.assertEqual(len(ios.calls), 1)


class AfterCallTests(unittest.TestCase):
    def test_split_adts(self):
        def frame(n):
            length = n + 7
            return bytes([0xFF, 0xF1, 0x60, 0x40 | (length >> 11), (length >> 3) & 0xFF,
                          ((length & 7) << 5) | 0x1F, 0xFC]) + b"x" * n
        data = frame(10) + frame(300) + frame(5) + b"\xff"
        self.assertEqual(split_adts(data), [(0, 17), (17, 307), (324, 12)])

    def test_windows_follow_language_gaps_and_length(self):
        rows = [{"start_time": 0, "end_time": 5, "language": "en"},
                {"start_time": 5.5, "end_time": 9, "language": "en"},
                {"start_time": 9.5, "end_time": 12, "language": "fr"},
                {"start_time": 20, "end_time": 24, "language": "fr"},
                {"start_time": 24.5, "end_time": 50, "language": "fr"}]
        w = plan_windows(rows)
        self.assertEqual([(x["language"], x["lines"]) for x in w], [("en", 2), ("fr", 1), ("fr", 1), ("fr", 1)])
        self.assertAlmostEqual(w[0]["end"], 9.2)


# ---------------------------------------------------------------- a whole call through the service


def adts(n_frames: int) -> bytes:
    out = b""
    for _ in range(n_frames):
        length = 7 + 20
        out += bytes([0xFF, 0xF1, 0x60, 0x40 | (length >> 11), (length >> 3) & 0xFF, ((length & 7) << 5) | 0x1F,
                      0xFC]) + b"\0" * 20
    return out


class FakeIOS:
    """Stands in for iOSService: speech engines, translation, OCR, AAC decoding, dictation and typing."""

    def __init__(self, paths, missing_locales=()):
        self.server = Server("iosservice", paths)
        self.calls: list[tuple[str, dict]] = []
        self.typed: list[str] = []
        self.missing = set(missing_locales)
        s = self.server
        for name in ("speech.start", "speech.stop", "dictation.start", "dictation.stop", "translate", "type.text",
                     "audio.decode", "ocr.read"):
            s.handle(name, self.make(name))

    def make(self, name):
        async def h(body, payload):
            self.calls.append((name, body))
            if name == "speech.start" and body["locale"] in self.missing:
                raise ChannelError("not_installed", body["locale"])
            if name == "translate":
                return {"texts": [f"[{body['target']}] {t}" for t in body["texts"]]}
            if name == "type.text":
                self.typed.append(body["text"])
                return {"typed": len(body["text"]), "app": "com.apple.TextEdit", "app_name": "TextEdit"}
            if name == "audio.decode":
                n = len(split_adts(payload)) * 1024
                return {"frames": n}, samples(n, 0.5).tobytes()
            if name == "ocr.read":
                return {"lines": [{"text": "Prochaines étapes du projet"}]}
            return {}
        return h

    def say(self, track, text, start, end, final, marker, locale="en-US", track_start_ms=None):
        if final:
            self.server.publish("audio", {"track": track, "index": int(start * RATE)},
                                samples(int((end - start) * RATE), marker).tobytes())
        self.server.publish("speech", {"track": track, "locale": locale, "text": text, "start": start, "end": end,
                                       "final": final, "track_start_ms": track_start_ms or 0})


class WholeCallTests(unittest.TestCase):
    def test_call_dictation_and_screen_text(self):
        from istore.service import IStoreService
        from iparse.service import IParseService
        d = Path(tempfile.mkdtemp(prefix="pcp", dir="/tmp"))
        paths = Paths(d)

        async def wait_for(cond, timeout=5.0):
            t = time.monotonic()
            while not cond():
                if time.monotonic() - t > timeout:
                    raise AssertionError("timed out")
                await asyncio.sleep(0.02)

        async def go():
            ios = FakeIOS(paths, missing_locales={"de-DE"})
            await ios.server.start()
            cap = Server("icapture", paths)
            cap.handle("call.status", lambda b, p: asyncio.sleep(0, {"active": False}))
            await cap.start()
            store_svc = IStoreService(paths, argon2={"memory_kib": 8192, "iterations": 1, "lanes": 1})
            store_task = asyncio.create_task(store_svc.run())
            w = FakeWhisper({
                0.1: {"text": "Thanks everyone for joining.", "language": "en"},
                0.2: {"text": "Bonjour à tous, merci d'être là.", "language": "fr", "probability": 0.97},
                0.3: {"text": "Nous devons finaliser le contrat avant vendredi.", "language": "fr", "probability": 0.98},
                0.4: {"text": "Great, let's do that.", "language": "en"},
                0.5: {"text": "Hallo zusammen.", "language": "de", "probability": 0.9,
                      "segments": [{"start": 0.2, "end": 1.0, "text": "Hallo zusammen."}]},
                0.7: {"text": "Remind me to call Priya.", "language": "en"},
            })
            parse = IParseService(paths, whisper=w)
            parse_task = asyncio.create_task(parse.run())
            st = await Client("istore", paths).connect()
            await st.call("store.setup", {"passphrase": "correct horse battery"})
            pc = await Client("iparse", paths).connect()
            got = {"transcript": [], "translation": [], "screen_text": [], "dictation": [], "transcript.done": []}
            for topic in got:
                await pc.subscribe(topic, lambda b, p, t=topic: got[t].append(b))
            await wait_for(lambda: cap.subscriber_count("call") and ios.server.subscriber_count("speech"))

            now = int(time.time() * 1000)
            event = str(uuid.uuid4())
            await st.call("store.put", {"table": "event", "rows": [{"id": event, "kind": "meeting", "source_app": "Zoom",
                                                                   "title": "Renewal", "started_at": now / 1000}]})
            cap.publish("call", {"state": "started", "event_id": event, "started_ms": now})
            await wait_for(lambda: sum(1 for c in ios.calls if c[0] == "speech.start") == 2)
            self.assertEqual({c[1]["locale"] for c in ios.calls if c[0] == "speech.start"}, {"en-US"})

            ios.say("mic", "thanks every one for", 0.0, 1.0, False, 0.1, track_start_ms=now + 500)
            ios.say("mic", "thanks everyone for joining", 0.0, 2.0, True, 0.1, track_start_ms=now + 500)
            ios.say("system", "bone sewer a two", 2.0, 4.5, True, 0.2, track_start_ms=now + 600)
            ios.say("system", "new deviant finalize", 5.0, 8.0, True, 0.3, track_start_ms=now + 600)
            await wait_for(lambda: any(c[0] == "speech.start" and c[1]["locale"] == "fr-FR" for c in ios.calls))
            ios.say("mic", "great let's do that", 8.5, 10.0, True, 0.4, track_start_ms=now + 500)
            await wait_for(lambda: sum(1 for t in got["translation"] if t.get("stage") == "final") >= 1 and
                           any(t["target"] == "fr" for t in got["translation"]))

            # A new slide in French.
            r = await st.call("media.put", {"row": {"event_id": event, "kind": "screenshot", "mime": "image/jpeg",
                                                    "wall_ms": now}}, b"\xff\xd8 jpeg")
            cap.publish("screenshot", {"event_id": event, "media_id": r["row"]["id"], "duplicate_of": None,
                                       "text": "Prochaines étapes du projet\nSignature du contrat avant vendredi"})
            cap.publish("screenshot", {"event_id": event, "media_id": r["row"]["id"], "duplicate_of": "x", "text": "y"})
            await wait_for(lambda: got["screen_text"])

            # Recording of the system track, then the call ends: after-call pass runs.
            await st.call("media.put", {"row": {"event_id": event, "kind": "audio_system", "mime": "audio/aac",
                                                "wall_ms": now}}, adts(200))
            cap.publish("call", {"state": "ended", "event_id": event})
            await wait_for(lambda: got["transcript.done"], timeout=10)

            # Dictation outside the call.
            ios.server.publish("hotkey", {"name": "dictation", "state": "down", "app": "com.apple.TextEdit",
                                          "wall_ms": now})
            await wait_for(lambda: any(c[0] == "dictation.start" for c in ios.calls))
            ios.say("dictation", "remind me to call pria", 0.0, 1.5, True, 0.7)
            await asyncio.sleep(0.1)
            ios.server.publish("hotkey", {"name": "dictation", "state": "up", "wall_ms": now + 2000})
            await wait_for(lambda: any(d["state"] == "done" for d in got["dictation"]))

            q = lambda table, **where: st.call("store.query", {"table": table, "where": where, "limit": 1000})
            segs = (await q("transcript_segment", event_id=event))["rows"]
            trans = (await q("translation"))["rows"]
            screen = (await q("screen_text"))["rows"]
            notes = (await q("note"))["rows"]
            ev_row = (await st.call("store.get", {"table": "event", "id": event}))["row"]
            status = await pc.call("parse.status")
            for c in (st, pc):
                await c.close()
            parse_task.cancel()
            await parse.on_stop()
            await parse.server.close()
            await store_svc.stop()
            await store_task
            await ios.server.close()
            await cap.close()
            return got, segs, trans, screen, notes, ev_row, ios, status

        got, segs, trans, screen, notes, ev_row, ios, status = asyncio.run(go())
        live = sorted((s for s in segs if s["engine"] != "whisper-after"), key=lambda s: s["start_time"])
        self.assertEqual([(s["speaker"], s["language"], s["text"]) for s in live], [
            ("You", "en", "Thanks everyone for joining."),
            ("Them", "fr", "Bonjour à tous, merci d'être là."),
            ("Them", "fr", "Nous devons finaliser le contrat avant vendredi."),
            ("You", "en", "Great, let's do that.")])
        self.assertAlmostEqual(live[0]["start_time"], 0.5)          # mic track started 0.5 s into the call
        self.assertAlmostEqual(live[1]["start_time"], 2.6)
        stages = [t["stage"] for t in got["transcript"] if t["id"] == live[0]["id"]]
        self.assertEqual(stages, ["partial", "live_final", "final"])
        by_seg = {t["segment_id"]: t for t in trans if t["segment_id"]}
        self.assertEqual(by_seg[live[1]["id"]]["text"], "[en] Bonjour à tous, merci d'être là.")
        self.assertEqual(by_seg[live[3]["id"]]["target_language"], "fr")       # mirrored into the meeting language
        self.assertNotIn(live[0]["id"], by_seg)                                  # before the meeting language was known
        self.assertEqual([(s["language"], s["engine"]) for s in screen], [("fr", "vision")])
        self.assertTrue(any(t["screen_text_id"] == screen[0]["id"] for t in trans))
        after = [s for s in segs if s["engine"] == "whisper-after"]
        # Both French lines fall in one window (system track starts 0.6 s into the call; window from 2.4 s, so
        # decoding starts at frame 28 = 1.792 s of the track); the stand-in answers one line 0.2 s into it.
        self.assertEqual([(a["speaker"], a["language"]) for a in after], [("Them", "fr")])
        self.assertAlmostEqual(after[0]["start_time"], 0.6 + 28 * 1024 / 16000 + 0.2, places=3)
        self.assertEqual(ev_row["processing_state"], "transcribed")
        self.assertEqual(ios.typed, ["Remind me to call Priya. "])
        self.assertEqual([(n["kind"], n["text"], n["target_app"], n["event_id"]) for n in notes],
                         [("dictation", "Remind me to call Priya.", "com.apple.TextEdit", None)])
        self.assertEqual(status["dictation"]["state"], "idle")
        self.assertEqual(status["last_call"]["tracks"]["system"]["engine_language"], "fr")


if __name__ == "__main__":
    unittest.main()
