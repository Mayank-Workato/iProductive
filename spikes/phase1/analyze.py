#!/usr/bin/env python3
"""Score a spike run: accuracy (WER + key terms), latency, and resource use.

usage: analyze.py EVENTS.jsonl [CPU.csv]
"""
import json, re, sys, os, statistics

HERE = os.path.dirname(os.path.abspath(__file__))
REF = json.load(open(os.path.join(HERE, "audio", os.environ.get("REF", "reference.json"))))

ONES = "zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen".split()
TENS = "_ _ twenty thirty forty fifty sixty seventy eighty ninety".split()
ORD = {"first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5, "fourteenth": 14}


def num_words(n):
    if n < 20: return ONES[n]
    if n < 100: return TENS[n // 10] + ("" if n % 10 == 0 else " " + ONES[n % 10])
    if n < 1000:
        r = ONES[n // 100] + " hundred"
        return r + ("" if n % 100 == 0 else " and " + num_words(n % 100))
    return str(n)


def ordinal_word(n):
    base = {1: "first", 2: "second", 3: "third", 4: "fourth", 5: "fifth", 14: "fourteenth"}
    return base.get(n, num_words(n) + "th")


def normalize(text):
    t = text.lower()
    t = re.sub(r"(\d+)(st|nd|rd|th)\b", lambda m: ordinal_word(int(m.group(1))), t)
    t = re.sub(r"\b(\d{1,3})(?:,(\d{3}))?\b", lambda m: num_words(int(m.group(1) + (m.group(2) or ""))) if int(m.group(1) + (m.group(2) or "")) < 1000 else m.group(0), t)
    t = t.replace("-", " ")
    t = re.sub(r"[^a-z0-9' ]+", " ", t)
    t = t.replace("and ", "and ")
    return t.split()


def wer(ref, hyp):
    d = list(range(len(hyp) + 1))
    for i, r in enumerate(ref, 1):
        prev, d[0] = d[0], i
        for j, h in enumerate(hyp, 1):
            cur = min(d[j] + 1, d[j - 1] + 1, prev + (r != h))
            prev, d[j] = d[j], cur
    return d[len(hyp)] / max(1, len(ref))


# Terms that matter for action items: names, dates, systems, numbers. Each term allows spelling variants.
KEY_TERMS = {
    "Priya": ["priya"], "Daniel": ["daniel"], "Acme": ["acme"], "Workato": ["workato"],
    "Salesforce": ["salesforce"], "NetSuite": ["netsuite", "net suite"], "MCP": ["mcp"],
    "Friday": ["friday"], "Thursday": ["thursday"], "Wednesday": ["wednesday"], "Monday": ["monday"],
    "December": ["december"], "fourteenth": ["fourteenth"], "250": ["two hundred and fifty", "two fifty", "250"],
    "forty five": ["forty five", "45"], "statement of work": ["statement of work", "sow"],
    "order form": ["order form"], "token": ["token"], "procurement": ["procurement"],
}


def load(path):
    return [json.loads(l) for l in open(path) if l.strip()]


def main():
    events = load(sys.argv[1])
    results = [e for e in events if e["kind"] == "result"]
    finals = sorted([e for e in results if e["final"]], key=lambda e: (e["start"], e["wall"]))
    start = next(e for e in events if e["kind"] == "start")
    done = next((e for e in events if e["kind"] == "done"), None)
    errors = [e for e in events if e["kind"] == "error"]

    # Apple may re-emit finals that overlap; keep text in time order, drop exact repeats.
    hyp_text = " ".join(e["text"] for e in finals)
    ref_text = " ".join(l["text"] for l in REF)
    ref_w, hyp_w = normalize(ref_text), normalize(hyp_text)
    w = wer(ref_w, hyp_w)

    hyp_joined = " ".join(hyp_w)
    hits = {k: any(v in hyp_joined for v in vs) for k, vs in KEY_TERMS.items()}
    recall = sum(hits.values()) / len(hits)

    # Per reference line: first-text and final latency
    def overlap(line_words, ev_words):
        s = set(line_words)
        return len(s & set(ev_words)) / max(1, len(s))

    first_lat, final_lat = [], []
    for line in REF:
        lw = normalize(line["text"])
        cand = [e for e in results if e["wall"] >= line["start"] and overlap(lw, normalize(e["text"])) >= 0.25 and normalize(e["text"])]
        if cand:
            first_lat.append(min(e["wall"] for e in cand) - line["start"])
        fin = [e for e in results if e["final"] and e["wall"] >= line["start"] and overlap(lw, normalize(e["text"])) >= 0.6]
        if fin:
            final_lat.append(min(e["wall"] for e in fin) - line["end"])

    def stats(xs):
        if not xs: return "n/a"
        xs = sorted(xs)
        return f"median {statistics.median(xs):.2f}s  p90 {xs[int(0.9 * (len(xs) - 1))]:.2f}s  max {xs[-1]:.2f}s  (n={len(xs)})"

    print(f"run:            {os.path.basename(sys.argv[1])}")
    print(f"audio:          {start['audioSeconds']:.1f}s at speed x{start['speed']}")
    if done: print(f"wall total:     {done['wall']:.1f}s")
    print(f"results:        {len(results)} ({len(finals)} final, {len(results) - len(finals)} partial), errors: {len(errors)}")
    print(f"WER:            {w * 100:.1f}%   ({len(ref_w)} ref words, {len(hyp_w)} hyp words)")
    print(f"key-term recall:{recall * 100:.0f}%   missed: {[k for k, v in hits.items() if not v] or 'none'}")
    print(f"first-text lag: {stats(first_lat)}   (from the moment an utterance starts)")
    print(f"final lag:      {stats(final_lat)}   (from the moment an utterance ends)")
    # Word lag: for the k-th word of each spoken line, when did it first appear on screen compared with
    # when it was spoken (estimated by spreading the line's words evenly over its duration)?
    def lcs(a, b):
        prev = [0] * (len(b) + 1)
        for x in a:
            cur = [0]
            for j, y in enumerate(b, 1):
                cur.append(prev[j - 1] + 1 if x == y else max(prev[j], cur[j - 1]))
            prev = cur
        return prev[-1]

    timeline = sorted(results, key=lambda e: e["wall"])
    word_lags, line_lags = [], []
    for line in REF:
        lw = normalize(line["text"]); n = len(lw)
        window = [e for e in timeline if line["start"] - 0.5 <= e["start"] <= line["end"] + 0.5 and e["wall"] >= line["start"]]
        latest, appear = {}, {}
        for e in window:
            key = e.get("utterance", round(e["start"], 1))
            latest[key] = normalize(e["text"])
            hyp = [w for k in sorted(latest) for w in latest[k]]
            got = min(n, lcs(lw, hyp))
            for k in range(1, got + 1):
                appear.setdefault(k, e["wall"])
        if len(appear) >= 0.8 * n:
            for k, t in appear.items():
                spoken = line["start"] + (k / n) * (line["end"] - line["start"])
                word_lags.append(max(0.0, t - spoken))
            line_lags.append(max(appear.values()) - line["end"])
    print(f"word lag:       {stats(word_lags)}   (word on screen minus word spoken)")
    print(f"sentence lag:   {stats(line_lags)}   (last word on screen minus sentence end)")
    inf = [e["inference"] for e in results if "inference" in e]
    if inf:
        qw = [e["queueWait"] for e in results if "queueWait" in e]
        rtf = [e["inference"] / max(0.01, e["audioDuration"]) for e in results if "inference" in e]
        print(f"inference:      median {statistics.median(inf):.2f}s  max {max(inf):.2f}s   queue wait median {statistics.median(qw):.2f}s max {max(qw):.2f}s")
        print(f"real-time factor (inference/audio): median {statistics.median(rtf):.2f}  max {max(rtf):.2f}")
        skipped = sum(e["count"] for e in events if e["kind"] == "skippedPartials")
        print(f"skipped stale partials: {skipped}")
    if len(sys.argv) > 2 and os.path.exists(sys.argv[2]):
        rows = [l.strip().split(",") for l in open(sys.argv[2]) if l.strip() and not l.startswith("t")]
        cpu = [float(r[1]) for r in rows]; rss = [float(r[2]) for r in rows]
        if cpu:
            print(f"cpu (% of one core, summed over procs): mean {statistics.mean(cpu):.0f}  peak {max(cpu):.0f}   peak RSS {max(rss) / 1024:.0f} MB")
    print("--- sample finals ---")
    for e in finals[:4]:
        print(f"[{e['start']:.1f}-{e['end']:.1f}] {e['text']}")
    if errors: print("errors:", errors[:2])


if __name__ == "__main__":
    main()
