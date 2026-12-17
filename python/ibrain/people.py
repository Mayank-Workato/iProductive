"""One person, one row: finds person rows that are the same person seen through different sources (Slack,
Gmail, Calendar, captions, Zoom) and merges them through iStore.

Merged only when it is safe to:
- the same full name (two words or more, accents and case ignored) and no two different emails or Slack ids
  among the rows;
- a row that is only an email address and a row with a name whose words make that address (alex.kim@,
  alexkim@, akim@, alex_kim@), when exactly one named row fits;
- all rows marked as you.
A first name alone (from captions) is never merged here; speakers.py links it to a meeting's attendees.
"""
from __future__ import annotations

import re
import unicodedata

from pc_common.channel import ChannelError


def norm(name: str | None) -> str:
    s = unicodedata.normalize("NFKD", name or "")
    s = "".join(c for c in s if not unicodedata.combining(c)).lower()
    s = re.sub(r"\(.*?\)", " ", s)                 # "Alex Kim (Acme)"
    s = re.sub(r"[^a-z0-9 ]+", " ", s)
    return " ".join(s.split())


def _email_fits(local: str, words: list[str]) -> bool:
    local = re.sub(r"[^a-z0-9._-]", "", local.lower())
    if len(words) < 2:
        return False
    first, last = words[0], words[-1]
    forms = {f"{first}.{last}", f"{first}{last}", f"{first}_{last}", f"{first}-{last}", f"{first[0]}{last}",
             f"{first[0]}.{last}", f"{last}.{first}"}
    return local in forms


def plan(people: list[dict]) -> list[tuple[str, list[str]]]:
    """[(keep_id, [ids merged into it])]."""
    parent = {p["id"]: p["id"] for p in people}
    by_id = {p["id"]: p for p in people}

    def find(x):
        while parent[x] != x:
            parent[x] = parent[parent[x]]
            x = parent[x]
        return x

    def members(root):
        return [i for i in parent if find(i) == root]

    def compatible(a, b) -> bool:
        ga, gb = members(find(a)), members(find(b))
        for col in ("email", "slack_id"):
            vals = {(by_id[i].get(col) or "").lower() for i in ga + gb} - {""}
            if len(vals) > 1:
                return False
        return True

    def union(a, b):
        ra, rb = find(a), find(b)
        if ra != rb and compatible(a, b):
            parent[rb] = ra

    me = [p["id"] for p in people if p.get("is_me")]
    for other in me[1:]:
        ra, rb = find(me[0]), find(other)
        if ra != rb:
            parent[rb] = ra                    # all "you" rows are one, whatever their addresses

    groups: dict[str, list[str]] = {}
    for p in people:
        n = norm(p.get("name"))
        if len(n.split()) >= 2 and "@" not in (p.get("name") or ""):
            groups.setdefault(n, []).append(p["id"])
    for ids in groups.values():
        for other in ids[1:]:
            union(ids[0], other)

    named = {}
    for p in people:
        n = norm(p.get("name"))
        if len(n.split()) >= 2 and "@" not in (p.get("name") or ""):
            named.setdefault(find(p["id"]), n.split())
    for p in people:
        email = p.get("email") or ""
        nm = p.get("name") or ""
        if not email or (nm and nm.lower() != email.lower() and "@" not in nm):
            continue
        local = email.split("@")[0]
        fits = [root for root, words in named.items() if root != find(p["id"]) and _email_fits(local, words)]
        if len(fits) == 1:
            union(fits[0], p["id"])

    out = []
    roots: dict[str, list[str]] = {}
    for i in parent:
        roots.setdefault(find(i), []).append(i)
    for ids in roots.values():
        if len(ids) < 2:
            continue
        keep = sorted(ids, key=lambda i: (not by_id[i].get("is_me"), not by_id[i].get("email"),
                                          by_id[i].get("created_at") or 0))[0]
        out.append((keep, [i for i in ids if i != keep]))
    return out


async def merge_job(store) -> int:
    """Merges what plan() finds. Returns the number of rows merged away."""
    try:
        people = (await store.call("store.query", {"table": "person", "limit": 10000}, timeout=30))["rows"]
    except ChannelError:
        return 0
    n = 0
    for keep, merge in plan(people):
        try:
            n += (await store.call("store.merge_people", {"keep": keep, "merge": merge}, timeout=30))["merged"]
        except ChannelError:
            continue
    return n
