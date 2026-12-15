"""Known call apps, browsers and web meeting services. Detection works for any app; this list
improves names and matches calendar events by their meeting link. Ported from CallApps.swift."""
from __future__ import annotations

APPS = {
    "us.zoom.xos": ("Zoom", ["zoom.us", "zoomgov.com"]),
    "com.amazon.Amazon-Chime": ("Amazon Chime", ["chime.aws", "chime.amazon"]),
    "com.microsoft.teams2": ("Microsoft Teams", ["teams.microsoft.com", "teams.live.com"]),
    "com.microsoft.teams": ("Microsoft Teams", ["teams.microsoft.com", "teams.live.com"]),
    "com.tinyspeck.slackmacgap": ("Slack", ["slack.com"]),
    "Cisco-Systems.Spark": ("Webex", ["webex.com"]),
    "com.cisco.webexmeetingsapp": ("Webex", ["webex.com"]),
    "com.apple.FaceTime": ("FaceTime", ["facetime.apple.com"]),
    "com.hnc.Discord": ("Discord", ["discord.com", "discord.gg"]),
    "net.whatsapp.WhatsApp": ("WhatsApp", ["whatsapp.com"]),
}

BROWSERS = {
    "com.google.Chrome": "Google Chrome",
    "com.apple.Safari": "Safari",
    "com.microsoft.edgemac": "Microsoft Edge",
    "org.mozilla.firefox": "Firefox",
    "company.thebrowser.Browser": "Arc",
    "com.brave.Browser": "Brave",
    "com.vivaldi.Vivaldi": "Vivaldi",
    "com.operasoftware.Opera": "Opera",
}

WEB_SERVICES = [
    ("Google Meet", ["Meet - ", "Meet – ", "Google Meet"], ["meet.google.com"]),
    ("Amazon Chime", ["Amazon Chime", "Chime"], ["chime.aws", "chime.amazon"]),
    ("Zoom", ["Zoom"], ["zoom.us"]),
    ("Microsoft Teams", ["Microsoft Teams"], ["teams.microsoft.com", "teams.live.com"]),
    ("Webex", ["Webex"], ["webex.com"]),
]

OWN_PREFIX = "com.personalcoach"


def is_browser(bundle_id: str | None) -> bool:
    return bundle_id in BROWSERS


def is_known_call_app(bundle_id: str | None) -> bool:
    return bundle_id in APPS


def link_hints(name: str, bundle_id: str | None) -> list[str]:
    if bundle_id in APPS:
        return APPS[bundle_id][1]
    for svc, _, links in WEB_SERVICES:
        if name.startswith(svc):
            return links
    return []


def all_links() -> list[str]:
    return [l for _, _, links in WEB_SERVICES for l in links] + [l for _, links in APPS.values() for l in links]


def web_service(title: str | None) -> str | None:
    if not title:
        return None
    for svc, hints, _ in WEB_SERVICES:
        if any(h in title for h in hints):
            return svc
    return None


def display_name(bundle_id: str | None, app_name: str, window_title: str | None) -> str:
    """"Google Meet (Google Chrome)" for a meeting in a browser; the app's own name otherwise."""
    if bundle_id in APPS:
        return APPS[bundle_id][0]
    if bundle_id in BROWSERS:
        svc = web_service(window_title)
        return f"{svc} ({BROWSERS[bundle_id]})" if svc else BROWSERS[bundle_id]
    return app_name


_NOISE = set(BROWSERS.values()) | {
    "Camera and microphone recording", "Microphone recording", "Camera recording", "Audio playing",
    "Google Chrome", "Mozilla Firefox", "High memory usage",
}


def clean_title(raw: str) -> str:
    """"Meet - abc-defg-hij - Camera and microphone recording - Google Chrome - Work" -> "Meet - abc-defg-hij"."""
    parts = []
    for p in raw.split(" - "):
        parts += p.split(" — ")
    parts = [p.strip() for p in parts if p.strip()]
    while len(parts) > 1 and (parts[-1] in _NOISE or (len(parts) >= 2 and parts[-2] in _NOISE)):
        parts.pop()
    parts = [p for p in parts if p not in _NOISE]
    title = " - ".join(parts)
    return title or raw


def describe(app: dict) -> tuple[str, str]:
    """(display name, meeting title) for an activity entry {bundle_id, name, titles}."""
    titles = app.get("titles") or []
    meeting = next((t for t in titles if web_service(t)), None)
    raw = meeting or (titles[0] if titles else None)
    name = display_name(app.get("bundle_id"), app.get("name") or "App", raw)
    title = clean_title(raw) if raw else ""
    return name, (title or name)
