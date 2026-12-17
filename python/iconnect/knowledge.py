"""Knowledge search: a short phrase goes to each ready server with role "knowledge" and the hits come back as
plain snippets. Only the phrase leaves the Mac, after redaction; each one is written to the outbound log.

A server's search tool is its config's `search_tool`, else the first allowed tool whose name starts with or
contains "search" (then "query", "find", "retrieve"). The phrase goes in the config's `search_arg`, else the
tool's first string parameter named query/q/search/text/keywords/question/prompt, else its first required
string parameter.
"""
from __future__ import annotations

import re

from .servers import allowed
from .sync import first, unwrap

QUERY_NAMES = ("query", "q", "search", "search_query", "text", "keywords", "question", "prompt", "input", "term")
LIMIT_NAMES = ("limit", "max_results", "top_k", "k", "count", "num_results", "size", "page_size")
TEXT_KEYS = ("snippet", "content", "text", "chunk", "body", "summary", "description", "answer", "excerpt", "value")
TITLE_KEYS = ("title", "name", "document_title", "page_title", "file_name", "subject", "source")
URL_KEYS = ("url", "link", "web_url", "webViewLink", "permalink", "href", "source_url")


def search_tool(tools: list[dict], config: dict) -> dict | None:
    if config.get("search_tool"):
        return next((t for t in tools if t.get("name") == config["search_tool"]), None)
    usable = [t for t in tools if allowed(t, config)]
    for word in ("search", "query", "find", "retrieve", "ask"):
        for t in usable:
            if t.get("name", "").lower().startswith(word):
                return t
        for t in usable:
            if word in t.get("name", "").lower():
                return t
    return None


def arguments(tool: dict, config: dict, phrase: str, limit: int) -> dict:
    schema = tool.get("inputSchema") or {}
    props = schema.get("properties") or {}
    name = config.get("search_arg")
    if not name:
        strings = [k for k, v in props.items() if isinstance(v, dict) and v.get("type") in ("string", None)]
        name = next((k for k in QUERY_NAMES if k in strings), None) \
            or next((k for k in schema.get("required") or [] if k in strings), None) \
            or (strings[0] if strings else "query")
    args = {name: phrase}
    for k in LIMIT_NAMES:
        if k in props and (props[k] or {}).get("type") in ("integer", "number"):
            args[k] = limit
            break
    for k, v in (config.get("search_extra") or {}).items():
        args.setdefault(k, v)
    return args


def snippets(result, server: str, limit: int) -> list[dict]:
    data = unwrap(result)
    items = _items(data)
    out = []
    for it in items:
        if isinstance(it, str):
            text, title, url = it, "", ""
        elif isinstance(it, dict):
            text = first(it, *TEXT_KEYS) or ""
            if isinstance(text, (dict, list)):
                text = _flatten(text)
            title = first(it, *TITLE_KEYS) or ""
            url = first(it, *URL_KEYS) or ""
            if not text and title:
                text = title
        else:
            continue
        text = _clean(str(text))
        if len(text) < 3:
            continue
        out.append({"source": server, "title": _clean(str(title))[:200], "url": str(url)[:500], "text": text[:1200]})
        if len(out) >= limit:
            break
    return out


def _items(data) -> list:
    if isinstance(data, list):
        return data
    if isinstance(data, str):
        parts = [p for p in re.split(r"\n\s*\n", data) if p.strip()]
        return parts
    if isinstance(data, dict):
        for k in ("results", "items", "documents", "hits", "matches", "chunks", "data", "records", "pages",
                  "answers", "content"):
            v = data.get(k)
            if isinstance(v, list):
                return v
            if isinstance(v, dict):
                inner = _items(v)
                if inner:
                    return inner
        if any(k in data for k in TEXT_KEYS):
            return [data]
    return []


def _flatten(v) -> str:
    if isinstance(v, list):
        return " ".join(_flatten(x) for x in v)
    if isinstance(v, dict):
        return " ".join(_flatten(x) for x in v.values() if isinstance(x, (str, list, dict)))
    return str(v)


def _clean(t: str) -> str:
    t = re.sub(r"<[^>]+>", " ", t)
    return re.sub(r"\s+", " ", t).strip()


def redact(text: str, rules: list[dict]) -> str:
    """Applies redaction rules ({pattern, is_regex, replacement}) to text that is about to leave the Mac."""
    for r in rules:
        pat = r.get("pattern") or ""
        if not pat:
            continue
        rep = r.get("replacement") or "[redacted]"
        try:
            rx = re.compile(pat if r.get("is_regex") else re.escape(pat), re.IGNORECASE)
        except re.error:
            continue
        text = rx.sub(rep, text)
    return text
