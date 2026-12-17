"""Coaching: how you spoke on a call, nudges while it runs, and after customer calls which parts of WSS
discovery were covered.

Talk numbers come from the transcript alone (your microphone track against everyone else): talk ratio, pace,
filler words (English, French, German), questions (open or closed), your longest monologue, and interruptions.
During a call two rules nudge you without the model: a monologue over 90 s, and over 80% of the talking in the
last 5 minutes.

After a customer call the local model tags the transcript against the Workato Selling System: the discovery
mantra (Current State to Acceptance Criteria), the four Value Drivers and CUP of MEDDPICC. Each area it marks
covered must come with a quote found in the transcript, or it is not counted. A second pass scores the seven
dimensions of the WSS Manager Coaching Rubric (1 Poor to 5 Elite) from those findings and the talk numbers, and
writes up to three strengths and three things to try next time. Scores are the model's estimate, not a manager's.
"""
from __future__ import annotations

import re
import time
import uuid

from . import insights
from .live import tokens

# ---------------------------------------------------------------- talk numbers

FILLERS = {
    "en": ["um", "uh", "erm", "uhm", "you know", "i mean", "kind of", "sort of", "basically", "literally"],
    "fr": ["euh", "bah", "ben", "en fait", "du coup", "genre", "voilà", "tu vois"],
    "de": ["äh", "ähm", "öhm", "halt", "quasi", "sozusagen", "eigentlich", "na ja", "irgendwie"],
}
_FILLER_RE = {lang: re.compile(r"(?<![\w'])(" + "|".join(re.escape(w) for w in sorted(ws, key=len, reverse=True))
                               + r")(?![\w'])", re.I) for lang, ws in FILLERS.items()}
OPEN_START = re.compile(
    r"^(what|how|why|which|where|who|tell me|walk me|describe|help me understand|talk me|"
    r"comment|pourquoi|qu'est-ce|quel|quelle|quels|quelles|où|racontez|expliquez|"
    r"wie|warum|was|welche|welcher|welches|wo|wer|erzähl|erklären)\b", re.I)
_SENTENCE = re.compile(r"[^.?!]+[.?!]?")
_LEAD = re.compile(r"^\W*((um|uh|erm|euh|äh|ähm|so|and|but|well|ok|okay|sorry|right|alors|et|mais|en fait|du coup|"
                   r"und|aber|also|ja|nun|okay)\W+)+", re.I)
GAP_S = 3.0           # silence that ends a monologue
MONOLOGUE_NUDGE_S = 90
SHARE_NUDGE, SHARE_WINDOW_S = 0.8, 300
NUDGE_COOLDOWN_S = 300


def _words(text: str) -> int:
    return len(re.findall(r"\w+", text))


def fillers(text: str, language: str | None) -> dict[str, int]:
    found: dict[str, int] = {}
    for m in _FILLER_RE.get((language or "en")[:2], _FILLER_RE["en"]).finditer(text):
        w = m[1].lower()
        found[w] = found.get(w, 0) + 1
    return found


def questions(text: str) -> list[tuple[str, bool]]:
    """(question, open?) for each sentence that ends with a question mark."""
    out = []
    for s in _SENTENCE.findall(text):
        s = s.strip()
        if s.endswith("?") and _words(s) >= 2:
            out.append((s, bool(OPEN_START.match(_LEAD.sub("", s)))))
    return out


def metrics(lines: list[dict]) -> dict:
    """lines: {t, end, me, text, language} sorted by t. Returns the numbers and their details."""
    mine = [x for x in lines if x["me"]]
    theirs = [x for x in lines if not x["me"]]
    dur = lambda x: max(0.0, (x.get("end") or x["t"]) - x["t"])
    my_s, their_s = sum(map(dur, mine)), sum(map(dur, theirs))
    words = sum(_words(x["text"]) for x in mine)
    fill: dict[str, int] = {}
    for x in mine:
        for w, n in fillers(x["text"], x.get("language")).items():
            fill[w] = fill.get(w, 0) + n
    qs = [q for x in mine for q in questions(x["text"])]
    # Monologues: your lines back to back (gaps under 3 s, nobody else talking for over a second between).
    longest, run_start, run_end, best = 0.0, None, None, None
    for x in mine:
        if run_end is not None and x["t"] - run_end < GAP_S and not any(
                run_end - 0.5 < y["t"] < x["t"] and dur(y) >= 1 for y in theirs):
            run_end = max(run_end, x.get("end") or x["t"])
        else:
            run_start, run_end = x["t"], x.get("end") or x["t"]
        if run_end - run_start > longest:
            longest, best = run_end - run_start, (run_start, run_end)

    def cut_in(a: list[dict], b: list[dict]) -> int:
        """Lines of a that start while a line of b is well under way and keeps going."""
        return sum(1 for x in a if any(y["t"] + 0.3 < x["t"] < (y.get("end") or y["t"]) - 0.8 for y in b))
    total = my_s + their_s
    return {
        "talk_ratio": round(my_s / total, 3) if total else None,
        "talk_s": round(my_s, 1), "listen_s": round(their_s, 1),
        "pace_wpm": round(words / (my_s / 60)) if my_s >= 30 else None,
        "words": words,
        "filler_per_100": round(sum(fill.values()) * 100 / words, 2) if words >= 50 else None,
        "fillers": dict(sorted(fill.items(), key=lambda kv: -kv[1])),
        "questions": len(qs), "open_questions": sum(o for _, o in qs),
        "question_examples": [q for q, o in qs if o][:6] or [q for q, _ in qs][:6],
        "longest_monologue_s": round(longest, 1), "longest_monologue_at": best and round(best[0], 1),
        "interruptions_by_you": cut_in(mine, theirs), "interruptions_of_you": cut_in(theirs, mine),
    }


def live_nudges(lines: list[dict], now_ms: int, call_age_s: float) -> list[tuple[str, str]]:
    """Rules checked every few seconds during a call. lines: LiveCall.ordered()."""
    if call_age_s < 180 or not lines:
        return []
    out = []
    last = lines[-1]
    if last["speaker"] == "You" and now_ms - last["end_ms"] < 8000:
        start = last["wall_ms"]
        end = last["end_ms"]
        for x in reversed(lines[:-1]):
            if x["speaker"] != "You" or start - x["end_ms"] > GAP_S * 1000:
                break
            start = x["wall_ms"]
        talk = (end - start) / 1000
        if talk >= MONOLOGUE_NUDGE_S:
            out.append(("monologue", f"You have been talking for {int(talk // 60)} min {int(talk % 60)} s. "
                                     "Check in with an open question."))
    recent = [x for x in lines if x["end_ms"] > now_ms - SHARE_WINDOW_S * 1000]
    me = sum(max(0, x["end_ms"] - x["wall_ms"]) for x in recent if x["speaker"] == "You")
    them = sum(max(0, x["end_ms"] - x["wall_ms"]) for x in recent if x["speaker"] != "You")
    if me + them >= 120_000 and me / (me + them) > SHARE_NUDGE:
        out.append(("talk_share", f"You have had {round(100 * me / (me + them))}% of the talking in the last 5 "
                                  "minutes. Ask, then listen."))
    return out


# ---------------------------------------------------------------- WSS coverage

# From the Workato Selling System: the discovery mantra, the four unified Value Drivers, CUP of MEDDPICC.
WSS_AREAS = [
    ("current_state", "Discovery", "Current State & Pain Points",
     "how things work today and what is undesirable about it (organizational, technical, personal pain)"),
    ("negative_effects", "Discovery", "Negative Effects",
     "what the current state costs: impact on revenue, cost, risk or compliance, ideally quantified"),
    ("desired_state", "Discovery", "Desired State", "how things should work once the problem is solved"),
    ("business_outcomes", "Discovery", "Specific Business Outcomes",
     "measurable results the buyer wants (KPIs, ROI, revenue, cost, risk or compliance numbers)"),
    ("solution_requirements", "Discovery", "Solution Requirements",
     "capabilities the buyer needs to get from the current to the desired state, in their words"),
    ("acceptance_criteria", "Discovery", "Acceptance Criteria",
     "how the buyer will measure whether a solution meets each requirement"),
    ("enterprise_agility", "Value Drivers", "Enterprise Agility",
     "innovating faster, time to first value, AI readiness, legacy modernization, IT backlog"),
    ("efficiency_orca", "Value Drivers", "Efficiency & OrCA",
     "doing more with less: manual work, headcount, operational and AI consumption cost"),
    ("risk_reduction", "Value Drivers", "Risk Reduction",
     "governance, security, compliance, shadow IT, AI governance, predictable AI cost"),
    ("revenue_growth", "Value Drivers", "Revenue Growth",
     "customer experience, revenue operations, retention, upsell and cross-sell, AI-enabled growth"),
    ("compelling_event", "CUP of MEDDPICC", "Compelling Event",
     "a time-bound reason to act now: a deadline, contract end, launch, audit"),
    ("first_value", "CUP of MEDDPICC", "Use Case for Rapid First Value", "a first use case that pays off quickly"),
    ("partners", "CUP of MEDDPICC", "Partner Ecosystem", "partners or system integrators in the opportunity"),
    ("metrics", "CUP of MEDDPICC", "Metrics", "numbers the buyer will use to justify the purchase"),
    ("economic_buyer", "CUP of MEDDPICC", "Economic Buyer", "who controls the budget and signs off"),
    ("decision_criteria", "CUP of MEDDPICC", "Decision Criteria", "what the buyer will compare options on"),
    ("decision_process", "CUP of MEDDPICC", "Decision Process",
     "steps, people and timeline to a decision: approvals, legal, procurement"),
    ("identify_pain", "CUP of MEDDPICC", "Identify Pain", "a pain the buyer confirmed matters to them"),
    ("champion", "CUP of MEDDPICC", "Champion", "someone on the buyer side with influence who pushes for this"),
    ("competition", "CUP of MEDDPICC", "Competition",
     "alternatives considered: other vendors, building it internally, doing nothing"),
]
RUBRIC = [
    ("value_drivers", "Value Drivers", "anchors the call in the buyer's business priorities and Value Drivers"),
    ("current_state", "Current State & Negative Effects", "uncovers, quantifies and implicates pain"),
    ("desired_state", "Desired State & Business Outcomes", "builds a business case with quantified outcomes"),
    ("solution_requirements", "Solution Requirements", "discovers and shapes requirements and acceptance criteria"),
    ("proof", "PoV, Trends, Proof Points", "brings relevant trends and customer stories"),
    ("discovery_questions", "Discovery Questions", "open, insightful 2nd/3rd-level questions in a logical flow"),
    ("communication", "Communication Style", "listens, validates, uses the buyer's language"),
]

_AREA = {"type": "object", "properties": {"covered": {"type": "boolean"}, "evidence": {"type": "string"}},
         "required": ["covered", "evidence"]}
COVERAGE_SCHEMA = {"type": "object", "properties": {
    "call_type": {"type": "string", "enum": ["customer", "internal", "other"]},
    **{k: _AREA for k, *_ in WSS_AREAS}}, "required": ["call_type"] + [k for k, *_ in WSS_AREAS]}

COVERAGE_SYSTEM = """You review a sales call transcript for {me} using the Workato Selling System. Lines are \
"[mm:ss] Speaker: text"; "You" is {me}. call_type: "customer" when people outside {me}'s company (a prospect, \
customer or partner) are on the call, "internal" when it is only colleagues, else "other". For each area, \
covered is true only when the call actually discussed it, and evidence is a short exact quote (under 25 words) \
copied from the transcript that shows it; otherwise covered is false and evidence is "".
Areas:
""" + "\n".join(f"- {k}: {d}" for k, _, _, d in WSS_AREAS)

SCORE_SCHEMA = {"type": "object", "properties": {
    "rubric": {"type": "object", "properties": {k: {"type": "object", "properties": {
        "level": {"type": "integer", "minimum": 1, "maximum": 5}, "reason": {"type": "string"}},
        "required": ["level", "reason"]} for k, *_ in RUBRIC}, "required": [k for k, *_ in RUBRIC]},
    "strengths": {"type": "array", "maxItems": 3, "items": {"type": "string"}},
    "try_next": {"type": "array", "maxItems": 3, "items": {"type": "string"}},
}, "required": ["rubric", "strengths", "try_next"]}

SCORE_SYSTEM = """You coach {me} after a customer call, using the WSS Manager Coaching Rubric. Levels: 1 Poor, \
2 Insufficient, 3 Average, 4 Uncommon, 5 Elite. Score each dimension only from the evidence given; when the \
call gave no evidence for a dimension, score it 1 or 2 and say so. reason: one short sentence.
Dimensions:
""" + "\n".join(f"- {k} ({t}): {d}" for k, t, d in RUBRIC) + """
strengths: up to 3 specific things {me} did well. try_next: up to 3 concrete things to do on the next call \
with this customer (for example a question to ask about an uncovered area). Be specific; no generic advice."""


def quoted(evidence: str, lines: list[dict]) -> bool:
    """The model's quote is in the transcript (most of its words in one line or two neighbouring lines)."""
    want = tokens(evidence)
    if len(want) < 3:
        return False
    for i in range(len(lines)):
        have = tokens(" ".join(x["text"] for x in lines[i:i + 2]))
        if len(want & have) / len(want) >= 0.7:
            return True
    return False


async def is_internal(store, event_id: str) -> bool | None:
    """True when every attendee with an email shares your email domain; None when nobody has an email."""
    att = (await store.call("store.attendees", {"event_id": event_id}))["attendees"]
    me = next((a for a in att if a.get("is_me")), None)
    if me is None:
        rows = (await store.call("store.query", {"table": "person", "where": {"is_me": 1}, "limit": 1}))["rows"]
        me = rows[0] if rows else None
    domain = (me or {}).get("email", "") or ""
    domain = domain.split("@")[-1].lower() if "@" in domain else None
    others = [(a.get("email") or "").split("@")[-1].lower() for a in att if not a.get("is_me") and a.get("email")]
    if not domain or not others:
        return None
    return all(d == domain for d in others)


async def coverage(svc, ev: dict, lines: list[dict]) -> tuple[str, dict]:
    """(call_type, {area: evidence or ""}) over the call; long calls are read in parts."""
    head = f"Meeting: {ev.get('title') or 'untitled'}\n\nTranscript:\n"
    found: dict[str, str] = {}
    votes: dict[str, int] = {}
    for part in insights._parts(lines):
        r, _ = await svc.chat.chat_json([{"role": "system", "content": COVERAGE_SYSTEM.format(me=svc.me())},
                                         {"role": "user", "content": head + insights._render(part)}],
                                        COVERAGE_SCHEMA, max_tokens=1600, timeout=300)
        votes[r.get("call_type") or "other"] = votes.get(r.get("call_type") or "other", 0) + 1
        for k, *_ in WSS_AREAS:
            a = r.get(k) or {}
            if a.get("covered") and k not in found and quoted(a.get("evidence") or "", part):
                found[k] = " ".join((a.get("evidence") or "").split())
    return max(votes, key=votes.get) if votes else "other", found


def _brief(m: dict) -> str:
    out = []
    if m.get("talk_ratio") is not None:
        out.append(f"You talked {round(m['talk_ratio'] * 100)}% of the time")
    if m.get("pace_wpm"):
        out.append(f"pace {m['pace_wpm']} words per minute")
    out.append(f"{m['questions']} questions ({m['open_questions']} open)")
    out.append(f"longest monologue {int(m['longest_monologue_s'])} s")
    if m.get("filler_per_100") is not None:
        out.append(f"{m['filler_per_100']} filler words per 100 words")
    return "; ".join(out) + "."


async def coach_meeting(svc, event_id: str, force: bool = False, wss: bool = True) -> dict | None:
    """Stores the talk numbers (coaching_metric) and, after customer calls with the model installed, WSS
    coverage, rubric levels and coaching notes."""
    store = svc.store
    if not force and (await store.call("store.count", {"table": "coaching_metric",
                                                       "where": {"event_id": event_id}}))["count"]:
        return None
    ev, lines = await insights.transcript_lines(store, event_id)
    if len(lines) < 4 or not any(x["me"] for x in lines):
        return None
    m = metrics(lines)
    now = time.time()

    def metric(name: str, value, detail: dict | None = None, model: str | None = None) -> dict:
        return {"id": str(uuid.uuid5(uuid.NAMESPACE_URL, f"metric:{event_id}:{name}")), "event_id": event_id,
                "name": name, "value": value, "detail_json": detail or {}, "model": model, "created_at": now}
    rows = [metric(k, m[k]) for k in ("talk_ratio", "pace_wpm", "questions", "open_questions",
                                       "interruptions_by_you", "interruptions_of_you") if m[k] is not None]
    rows.append(metric("filler_per_100", m["filler_per_100"], {"words": m["fillers"]}))
    rows.append(metric("longest_monologue_s", m["longest_monologue_s"], {"at": m["longest_monologue_at"]}))
    rows.append(metric("talk_s", m["talk_s"], {"listen_s": m["listen_s"], "words": m["words"],
                                                "questions": m["question_examples"]}))
    notes: list[dict] = []
    result = {"metrics": m, "call_type": None, "covered": {}, "rubric": {}}
    internal = await is_internal(store, event_id)
    if wss and internal is not True and svc.chat.installed():
        call_type, found = await coverage(svc, ev, lines)
        result["call_type"] = call_type
        if call_type == "customer" or internal is False:
            key = svc.chat.key
            rows.append(metric("wss.call", 1, {"call_type": call_type}, key))
            for k, group, title, _ in WSS_AREAS:
                rows.append(metric(f"wss.{k}", 1 if k in found else 0,
                                   {"group": group, "title": title, "evidence": found.get(k, "")}, key))
            result["covered"] = found
            have = [f"- {t} ({g}): \"{found[k]}\"" for k, g, t, _ in WSS_AREAS if k in found]
            missing = [t for k, _, t, _ in WSS_AREAS if k not in found]
            body = (f"Meeting: {ev.get('title') or 'untitled'}\nTalk: {_brief(m)}\n"
                    f"Questions {svc.me()} asked: " + (" | ".join(m["question_examples"]) or "none") + "\n\n"
                    "Covered, with evidence:\n" + ("\n".join(have) or "- nothing") + "\n\nNot covered: "
                    + (", ".join(missing) or "nothing"))
            r, _ = await svc.chat.chat_json([{"role": "system", "content": SCORE_SYSTEM.format(me=svc.me())},
                                             {"role": "user", "content": body}], SCORE_SCHEMA, max_tokens=900,
                                            timeout=240)
            for k, title, _ in RUBRIC:
                g = (r.get("rubric") or {}).get(k) or {}
                lvl = g.get("level")
                if isinstance(lvl, int) and 1 <= lvl <= 5:
                    rows.append(metric(f"rubric.{k}", lvl, {"title": title, "reason": g.get("reason") or ""}, key))
                    result["rubric"][k] = lvl
            for cat in ("strengths", "try_next"):
                for i, t in enumerate((r.get(cat) or [])[:3]):
                    notes.append({"id": str(uuid.uuid5(uuid.NAMESPACE_URL, f"coach:{event_id}:{cat}:{i}")),
                                  "event_id": event_id, "category": "strength" if cat == "strengths" else "try_next",
                                  "text": " ".join(t.split()), "model": key, "created_at": now})
    old = (await store.call("store.query", {"table": "coaching_metric", "where": {"event_id": event_id},
                                            "limit": 500}))["rows"]
    stale = [o["id"] for o in old if o["id"] not in {r["id"] for r in rows}]
    if stale:
        await store.call("store.delete", {"table": "coaching_metric", "ids": stale})
    old_notes = (await store.call("store.query", {"table": "coaching_note", "where": {"event_id": event_id},
                                                  "limit": 100}))["rows"]
    if old_notes:
        await store.call("store.delete", {"table": "coaching_note", "ids": [n["id"] for n in old_notes]})
    await store.call("store.put", {"table": "coaching_metric", "rows": rows})
    if notes:
        await store.call("store.put", {"table": "coaching_note", "rows": notes})
    result["notes"] = len(notes)
    return result


# ---------------------------------------------------------------- reading

def scorecard(metric_rows: list[dict], note_rows: list[dict]) -> dict:
    """One meeting's numbers, WSS coverage, rubric and notes, as iShow shows them."""
    import json

    def detail(r):
        d = r.get("detail_json")
        if isinstance(d, str):
            try:
                return json.loads(d)
            except ValueError:
                return {}
        return d or {}
    by = {r["name"]: r for r in metric_rows}
    talk = {k: by[k]["value"] for k in ("talk_ratio", "pace_wpm", "questions", "open_questions", "filler_per_100",
                                         "longest_monologue_s", "interruptions_by_you", "interruptions_of_you")
            if k in by}
    if "filler_per_100" in by:
        talk["fillers"] = detail(by["filler_per_100"]).get("words") or {}
    if "talk_s" in by:
        talk["question_examples"] = detail(by["talk_s"]).get("questions") or []
    wss = None
    if "wss.call" in by:
        wss = [{"key": k, "group": g, "title": t, "covered": bool(by.get(f"wss.{k}", {}).get("value")),
                "evidence": detail(by.get(f"wss.{k}", {})).get("evidence") or ""} for k, g, t, _ in WSS_AREAS]
    rubric = [{"key": k, "title": t, "level": int(by[f"rubric.{k}"]["value"]),
               "reason": detail(by[f"rubric.{k}"]).get("reason") or ""} for k, t, _ in RUBRIC if f"rubric.{k}" in by]
    return {"talk": talk, "wss": wss, "rubric": rubric,
            "strengths": [n["text"] for n in note_rows if n["category"] == "strength"],
            "try_next": [n["text"] for n in note_rows if n["category"] == "try_next"]}


async def trends(store, limit: int = 20) -> dict:
    """Your numbers over the last calls with coaching, newest first, and their averages."""
    evs = (await store.call("store.query", {"table": "event", "where": {"kind": "meeting"},
                                            "order_by": "started_at desc", "limit": limit * 3}))["rows"]
    ids = [e["id"] for e in evs]
    if not ids:
        return {"calls": [], "average": {}}
    rows = (await store.call("store.query", {"table": "coaching_metric", "where": {"event_id": ids},
                                             "limit": 20000}))["rows"]
    per: dict[str, dict] = {}
    for r in rows:
        per.setdefault(r["event_id"], {})[r["name"]] = r["value"]
    calls = []
    for e in evs:
        m = per.get(e["id"])
        if not m:
            continue
        cov = [m.get(f"wss.{k}") for k, *_ in WSS_AREAS] if "wss.call" in m else None
        rub = [m[f"rubric.{k}"] for k, *_ in RUBRIC if f"rubric.{k}" in m]
        calls.append({"id": e["id"], "title": e.get("title"), "started_at": e.get("started_at"),
                      "talk_ratio": m.get("talk_ratio"), "pace_wpm": m.get("pace_wpm"),
                      "filler_per_100": m.get("filler_per_100"), "questions": m.get("questions"),
                      "open_questions": m.get("open_questions"), "longest_monologue_s": m.get("longest_monologue_s"),
                      "wss_covered": sum(1 for c in cov if c) if cov else None,
                      "wss_total": len(WSS_AREAS) if cov else None,
                      "rubric_avg": round(sum(rub) / len(rub), 1) if rub else None})
        if len(calls) >= limit:
            break

    def avg(k):
        xs = [c[k] for c in calls if c.get(k) is not None]
        return round(sum(xs) / len(xs), 2) if xs else None
    return {"calls": calls, "average": {k: avg(k) for k in ("talk_ratio", "pace_wpm", "filler_per_100", "questions",
                                                            "open_questions", "longest_monologue_s", "wss_covered",
                                                            "rubric_avg")}}
