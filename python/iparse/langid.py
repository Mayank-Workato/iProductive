"""Language of a line, limited to English, French and German.

Speech: Whisper's detection on the line's audio (see whisper.pick_language). Text (screen text, typed text,
or a line Whisper did not see): common function words and letters that only one language uses.
"""
from __future__ import annotations

from .text import words

LANGUAGES = ("en", "fr", "de")
LOCALES = {"en": "en-US", "fr": "fr-FR", "de": "de-DE"}
WHISPER_NAMES = {"english": "en", "french": "fr", "german": "de"}

_STOP = {
    "en": set("the and of to a in is it you that was for on are with as i his they be at one have this from or had "
              "by not but what all were we when your can said there use an each which she do how their if will up "
              "about out many then them these so some her would make like him into time has look two more go see no "
              "could people my than first been who its now our just thanks yes okay let's we'll i'll don't it's "
              "should need send by friday monday".split()),
    "fr": set("le la les de des du un une et est en que qui dans pour pas sur au aux ce ces cette il elle ils elles "
              "nous vous je tu on ne se sa son ses leur leurs avec mais ou où donc car plus très bien aussi comme "
              "être avoir fait faire c'est j'ai n'est qu'il d'un d'une l'on merci oui non bonjour alors voilà "
              "avant après vendredi lundi nos notre votre vos".split()),
    "de": set("der die das und ist nicht ein eine einen einem einer zu den von mit sich des auf für im dem es "
              "an auch als bei wir ihr sie er ich du wie noch nach aus oder aber wenn nur so schon hat haben sind "
              "war werden wird kann können müssen danke ja nein guten morgen bitte also dass über unser unsere "
              "freitag montag seit läuft".split()),
}
_LETTERS = {"fr": set("éèêàçùûôîœ"), "de": set("äöüß")}


def detect_text(text: str) -> tuple[str | None, float]:
    """(language, confidence 0..1). None when there is too little to go on."""
    ws = words(text)
    if not ws:
        return None, 0.0
    scores = {lang: sum(1 for w in ws if w in stop) for lang, stop in _STOP.items()}
    lowered = text.lower()
    for lang, letters in _LETTERS.items():
        scores[lang] += sum(0.5 for c in lowered if c in letters)
    best = max(scores, key=lambda k: scores[k])
    total = sum(scores.values())
    if scores[best] < 1:
        return None, 0.0
    return best, scores[best] / total if total else 0.0


def language_of_locale(locale: str | None) -> str:
    return (locale or "en").split("-")[0].split("_")[0].lower()


def locale_for(lang: str, preferred: dict[str, str] | None = None) -> str:
    return (preferred or {}).get(lang) or LOCALES.get(lang, "en-US")
