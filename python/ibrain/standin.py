"""A stand-in for llama-server in tests: the same HTTP endpoints, answers made by simple rules.

Chat: the live-suggestion prompt gets action items from "I'll ..." / "can you ..." lines and questions from
lines ending in "?"; the answer prompt answers from snippet 1; any other prompt gets the smallest JSON that
fits its schema (`replies` can script answers by a word in the prompt). Embeddings are hashed bags of words,
so texts sharing words are close. Run alone: python/run.py ibrain standin --port 47911
"""
from __future__ import annotations

import hashlib
import json
import math
import re
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DIM = 768
STOP = {"the", "a", "an", "and", "or", "to", "of", "in", "on", "for", "is", "are", "do", "does", "you", "we",
        "i", "it", "that", "this", "with", "what", "how", "which", "can", "could", "our", "your", "by", "be"}


def embed(text: str) -> list[float]:
    v = [0.0] * DIM
    for w in re.findall(r"\w+", text.lower()):
        if w in STOP or len(w) < 2:
            continue
        h = int.from_bytes(hashlib.blake2b(w.encode(), digest_size=8).digest(), "big")
        v[h % DIM] += 1.0 if (h >> 32) & 1 else -1.0
    n = math.sqrt(sum(x * x for x in v)) or 1.0
    return [x / n for x in v]


def fill(schema: dict):
    t = schema.get("type")
    if "enum" in schema:
        return schema["enum"][0]
    if t == "object":
        return {k: fill(v) for k, v in (schema.get("properties") or {}).items()}
    if t == "array":
        return []
    if t in ("integer", "number"):
        return 0
    if t == "boolean":
        return False
    return "stand-in"


_LINE = re.compile(r"^\[(\d\d:\d\d)\] ([^:]+): (.*)$")


def live_answer(prompt: str) -> dict:
    out = {"action_items": [], "reminders": [], "nudges": [], "questions": []}
    new = prompt.split("NEW lines:", 1)[-1]
    for raw in new.splitlines():
        m = _LINE.match(raw.strip())
        if not m:
            continue
        speaker, text = m[2], m[3]
        due = next((d for d in ("today", "tomorrow", "Friday", "Monday", "next week") if d.lower() in text.lower()), "")
        a = re.search(r"\b(?:I'll|I will|we'll|we will)\s+(.+?)(?:[.!]|$)", text, re.I)
        if a:
            mine = speaker == "You"
            out["action_items"].append({"text": a[1][0].upper() + a[1][1:], "owner": "me" if mine else speaker,
                                        "direction": "mine" if mine else "theirs", "due": due})
            continue
        b = re.search(r"\b(?:can|could) you\s+(.+?)(?:\?|$)", text, re.I)
        if b and speaker != "You":
            out["action_items"].append({"text": b[1][0].upper() + b[1][1:], "owner": "me", "direction": "mine",
                                        "due": due})
            continue
        if text.rstrip().endswith("?") and speaker != "You":
            words = [w for w in re.findall(r"[A-Za-z]+", text) if w.lower() not in STOP and not w[0].isupper()]
            out["questions"].append({"question": text, "search": " ".join(words[:6]) or text[:40]})
        if "remind" in text.lower():
            out["reminders"].append({"text": "Mention the open item"})
    if "Over time by" in prompt:
        out["nudges"].append({"text": "The call is over time; agree next steps."})
    return out


def notes_answer(prompt: str, full: bool) -> dict:
    """Meeting notes: items as in a live call, decisions from "agreed"/"decided", questions left open."""
    found = live_answer(prompt.replace("NEW lines:", ""))
    lines = [m[3] for m in (_LINE.match(x.strip()) for x in prompt.splitlines()) if m]
    if not lines:   # notes of parts: "- (part n) ..." lines
        lines = [x.strip()[2:] for x in prompt.splitlines() if x.strip().startswith("- (part")]
    title = re.search(r"^Meeting: (.+)$", prompt, re.M)
    summary = [f"Discussed {title[1] if title else 'the meeting'}."] + [l for l in lines[:3]]
    if not full:
        return {"notes": lines[:5], "action_items": found["action_items"]}
    return {"summary": summary[:8], "decisions": [l for l in lines if re.search(r"\b(agreed|decided)\b", l, re.I)],
            "action_items": found["action_items"], "open_questions": [q["question"] for q in found["questions"]][:6]}


_MSG = re.compile(r"^\[(\d+)\] (.+?) on (\w+)(?: — [^:]*)?: (.*)$")


COVERAGE_CUES = {
    "current_state": ["today we", "currently", "right now"], "negative_effects": ["costs us", "hours a week"],
    "desired_state": ["ideally"], "business_outcomes": ["reduce", "save"], "solution_requirements": ["needs to"],
    "acceptance_criteria": ["measure success"], "efficiency_orca": ["manual"], "risk_reduction": ["audit", "compliance"],
    "compelling_event": ["deadline", "renewal"], "economic_buyer": ["signs off", "budget"],
    "competition": ["mulesoft", "boomi", "build it ourselves"], "decision_process": ["procurement"],
}


def coverage_answer(prompt: str) -> dict:
    """Areas whose cue words are in a line, quoting it; plus one quote that is not in the call (champion), which
    iBrain must drop."""
    lines = [m[3] for m in (_LINE.match(x.strip()) for x in prompt.splitlines()) if m]
    out = {"call_type": "internal" if "Meeting: Team" in prompt else "customer"}
    for k in ("current_state", "negative_effects", "desired_state", "business_outcomes", "solution_requirements",
              "acceptance_criteria", "enterprise_agility", "efficiency_orca", "risk_reduction", "revenue_growth",
              "compelling_event", "first_value", "partners", "metrics", "economic_buyer", "decision_criteria",
              "decision_process", "identify_pain", "champion", "competition"):
        hit = next((l for l in lines for c in COVERAGE_CUES.get(k, []) if c in l.lower()), None)
        out[k] = {"covered": bool(hit), "evidence": hit or ""}
    out["champion"] = {"covered": True, "evidence": "I will personally push this through our steering committee"}
    return out


def commit_answer(prompt: str) -> dict:
    items = []
    for raw in prompt.splitlines():
        m = _MSG.match(raw.strip())
        if not m:
            continue
        n, who, text = int(m[1]), m[2], m[4]
        due = next((d for d in ("today", "tomorrow", "Friday", "Monday", "next week") if d.lower() in text.lower()), "")
        a = re.search(r"\b(?:I'll|I will)\s+(.+?)(?:[.!]|$)", text, re.I)
        b = re.search(r"\b(?:can|could) you\s+(.+?)(?:\?|$)", text, re.I)
        if a:
            items.append({"message": n, "text": a[1][0].upper() + a[1][1:], "owner": "me" if who == "me" else who,
                          "direction": "mine" if who == "me" else "theirs", "due": due})
        elif b and who != "me":
            items.append({"message": n, "text": b[1][0].upper() + b[1][1:], "owner": "me", "direction": "mine",
                          "due": due})
    return {"items": items}


def _section(prompt: str, head: str) -> list[str]:
    part = prompt.split(head, 1)
    if len(part) < 2:
        return []
    out = []
    for x in part[1].splitlines()[1:]:
        if not x.startswith("- "):
            break
        out.append(x[2:])
    return out


def brief_answer(prompt: str) -> dict:
    earlier = re.findall(r"^Earlier meeting [^:]+: (.+)$", prompt, re.M)
    items = _section(prompt, "Open action items:")
    return {"context": [f"Last met about {t}." for t in earlier][:5], "open_items": items[:6],
            "talking_points": [f"Follow up: {items[0]}"] if items else []}


def digest_answer(prompt: str) -> dict:
    meetings = _section(prompt, "Meetings:")
    focus = _section(prompt, "Overdue:") + _section(prompt, "Due today:") + _section(prompt, "Waiting for your reply:")
    return {"headline": f"{len(meetings)} meeting{'s' if len(meetings) != 1 else ''} today.", "focus": focus[:5]}


def draft_answer(system: str, prompt: str) -> dict:
    """A follow-up email from the notes' bullets, or a reply to the conversation's last line."""
    if "follow-up email" in system:
        to = re.search(r"^Writing to: (.+)$", prompt, re.M)
        first = (to[1].split(",")[0].split(" ")[0] if to else "there")
        title = re.search(r"^Meeting: (.+?) on ", prompt, re.M)
        bullets = [ln for ln in prompt.splitlines() if ln.startswith("- ")][:4]
        return {"subject": f"Follow-up: {title[1] if title else 'our call'}",
                "body": f"Hi {first},\n\nThank you for your time today.\n\n" + "\n".join(bullets)
                        + "\n\nBest,\nYou"}
    last = [ln for ln in prompt.splitlines() if ": " in ln][-1:] or ["?: ?"]
    subject = re.search(r"subject: (.+)$", prompt, re.M)
    return {"subject": f"Re: {subject[1]}" if subject else "",
            "body": f"Thanks, I will come back to you on this. ({last[0].split(': ', 1)[1][:40]})"}


class StandInLlama:
    def __init__(self, port: int = 0):
        self.port = port
        self.requests: list[dict] = []
        self.replies: dict[str, dict] = {}   # a word in the prompt -> the JSON answer to give
        self.delay = 0.0
        self.httpd: ThreadingHTTPServer | None = None

    @property
    def url(self) -> str:
        return f"http://127.0.0.1:{self.port}"

    def chat(self, body: dict) -> dict:
        msgs = body.get("messages") or []
        system = next((m["content"] for m in msgs if m.get("role") == "system"), "")
        user = "\n".join(m["content"] for m in msgs if m.get("role") == "user")
        schema = ((body.get("response_format") or {}).get("json_schema") or {}).get("schema") or {}
        for word, answer in self.replies.items():
            if word in user or word in system:
                return answer
        if "action_items" in (schema.get("properties") or {}) and "NEW lines" in user:
            return live_answer(user)
        props = schema.get("properties") or {}
        if "decisions" in props or "notes" in props:
            return notes_answer(user, "decisions" in props)
        if "message" in ((props.get("items") or {}).get("items") or {}).get("properties", {}):
            return commit_answer(user)
        if "call_type" in props and "acceptance_criteria" in props:
            return coverage_answer(user)
        if "rubric" in props:
            return {"rubric": {k: {"level": 3, "reason": "Stand-in reason."}
                               for k in (props["rubric"].get("properties") or {})},
                    "strengths": ["Opened with the customer's current process."],
                    "try_next": ["Ask who signs off on the budget and when."]}
        if "talking_points" in props:
            return brief_answer(user)
        if set(props) == {"subject", "body"}:
            return draft_answer(system, user)
        if "headline" in props:
            return digest_answer(user)
        if "numbered snippets" in system:
            m = re.search(r"\[1\] \([^)]*\) ([^.\n]+\.?)", user)
            return {"answer": m[1] if m else "", "used": [1] if m else []}
        return fill(schema) if schema else {"text": "stand-in"}

    def start(self) -> "StandInLlama":
        outer = self

        class H(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def _send(self, code, obj):
                data = json.dumps(obj).encode()
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def do_GET(self):
                if self.path == "/health":
                    self._send(200, {"status": "ok"})
                elif self.path == "/v1/models":
                    self._send(200, {"data": [{"id": "stand-in"}]})
                else:
                    self._send(404, {"error": "not found"})

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
                outer.requests.append({"path": self.path, "body": body})
                if outer.delay:
                    import time
                    time.sleep(outer.delay)
                if self.path == "/v1/embeddings":
                    inp = body.get("input")
                    texts = [inp] if isinstance(inp, str) else inp
                    self._send(200, {"data": [{"index": i, "embedding": embed(t)} for i, t in enumerate(texts)],
                                     "model": "stand-in"})
                elif self.path == "/v1/chat/completions":
                    answer = outer.chat(body)
                    self._send(200, {"choices": [{"message": {"role": "assistant", "content": json.dumps(answer)}}],
                                     "usage": {"prompt_tokens": 100, "completion_tokens": 20},
                                     "timings": {"predicted_per_second": 50.0}})
                else:
                    self._send(404, {"error": "not found"})

        self.httpd = ThreadingHTTPServer(("127.0.0.1", self.port), H)
        self.port = self.httpd.server_address[1]
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()
        return self

    def stop(self) -> None:
        if self.httpd:
            self.httpd.shutdown()
            self.httpd.server_close()
            self.httpd = None

    def chats(self) -> list[dict]:
        return [r["body"] for r in self.requests if r["path"] == "/v1/chat/completions"]


def main(argv=None):
    import argparse
    import time
    ap = argparse.ArgumentParser(prog="ibrain standin")
    ap.add_argument("--port", type=int, default=47911)
    a = ap.parse_args(argv)
    s = StandInLlama(a.port).start()
    print(f"stand-in model server on {s.url}", flush=True)
    try:
        while True:
            time.sleep(3600)
    except KeyboardInterrupt:
        s.stop()
