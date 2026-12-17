"""Speaker separation on the "Them" track after a call, with sherpa-onnx (pyannote segmentation 3.0 and the
3D-Speaker CAM++ voice model), all on this Mac.

Installed by scripts/vendor-speakers.sh from files you download yourself (see docs/PLAN.md › Phase 8). Until then
`available()` is False and speakers.py names lines from captions and attendees only.

Each voice also gets a voiceprint (a CAM++ vector, stored in `embedding` with owner_kind "voice" and the person's
id once a caption names it), so a voice heard in an earlier call is recognised in the next one.
"""
from __future__ import annotations

import logging
import math
from array import array
from pathlib import Path

log = logging.getLogger("pc.ibrain.diarize")
SEGMENTATION = "speakers/sherpa-onnx-pyannote-segmentation-3-0/model.onnx"
VOICE = "speakers/3dspeaker_speech_campplus_sv_en_voxceleb_16k.onnx"
VOICE_MODEL = "campplus-voxceleb"
RATE = 16_000
SAME_VOICE = 0.6        # cosine similarity of two voiceprints of one person (CAM++ on VoxCeleb: EER near 0.5)


def _files(base: Path) -> tuple[Path, Path]:
    from .llm import model_file
    return model_file(base, SEGMENTATION), model_file(base, VOICE)


def available(base: Path) -> bool:
    try:
        import sherpa_onnx  # noqa: F401
    except ImportError:
        return False
    seg, voice = _files(base)
    return seg.exists() and voice.exists()


def separate(base: Path, samples: array, speakers: int | None = None, threads: int = 4) -> list[tuple[float, float, int]]:
    """(start s, end s, voice index) turns, in time order. speakers: how many voices, when known."""
    import sherpa_onnx
    seg, voice = _files(base)
    config = sherpa_onnx.OfflineSpeakerDiarizationConfig(
        segmentation=sherpa_onnx.OfflineSpeakerSegmentationModelConfig(
            pyannote=sherpa_onnx.OfflineSpeakerSegmentationPyannoteModelConfig(model=str(seg)),
            num_threads=threads),
        embedding=sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=str(voice), num_threads=threads),
        clustering=sherpa_onnx.FastClusteringConfig(num_clusters=speakers if speakers and speakers > 1 else -1,
                                                    threshold=0.5),
        min_duration_on=0.3, min_duration_off=0.5)
    if not config.validate():
        raise RuntimeError("speaker separation: model files not valid")
    sd = sherpa_onnx.OfflineSpeakerDiarization(config)
    result = sd.process(samples.tolist() if hasattr(samples, "tolist") else list(samples)).sort_by_start_time()
    return [(r.start, r.end, r.speaker) for r in result]


def voiceprints(base: Path, samples: array, turns: list[tuple[float, float, int]], threads: int = 4,
                max_s: float = 30.0) -> dict[int, list[float]]:
    """One normalised voiceprint per voice, from up to max_s seconds of its longest turns."""
    import sherpa_onnx
    _, voice = _files(base)
    ex = sherpa_onnx.SpeakerEmbeddingExtractor(sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=str(voice),
                                                                                          num_threads=threads))
    out = {}
    for v in sorted({t[2] for t in turns}):
        mine = sorted((t for t in turns if t[2] == v), key=lambda t: t[1] - t[0], reverse=True)
        chunk, total = array("f"), 0.0
        for s, e, _ in mine:
            if total >= max_s:
                break
            chunk.extend(samples[int(s * RATE):int(e * RATE)])
            total += e - s
        if total < 1.5:
            continue
        st = ex.create_stream()
        st.accept_waveform(sample_rate=RATE, waveform=chunk.tolist())
        st.input_finished()
        vec = ex.compute(st)
        n = math.sqrt(sum(x * x for x in vec)) or 1.0
        out[v] = [x / n for x in vec]
    return out


def label_segments(segments: list[dict], turns: list[tuple[float, float, int]], offset_s: float = 0.0) -> None:
    """Sets segment["voice"] to the voice heard most during it (segments in call seconds; turns in track
    seconds, offset_s = where the track starts in the call)."""
    for s in segments:
        a, b = (s.get("start_time") or 0) - offset_s, (s.get("end_time") or 0) - offset_s
        heard: dict[int, float] = {}
        for ts, te, v in turns:
            o = min(b, te) - max(a, ts)
            if o > 0:
                heard[v] = heard.get(v, 0.0) + o
        if heard:
            s["voice"] = max(heard.items(), key=lambda kv: kv[1])[0]


def best_person(print_: list[float], known: dict[str, list[float]]) -> tuple[str | None, float]:
    """The person whose stored voiceprint is closest, if close enough."""
    best, score = None, 0.0
    for pid, v in known.items():
        c = sum(x * y for x, y in zip(print_, v))
        if c > score:
            best, score = pid, c
    return (best, score) if score >= SAME_VOICE else (None, score)


async def load_track(store, ios, event_id: str, kind: str = "audio_system", minutes: float = 10.0):
    """The call's recorded track as 16 kHz samples, decoded by iOSService in pieces (a channel payload is at
    most 64 MiB). Returns (samples, offset seconds in the call) or (None, 0)."""
    import json
    from iparse.aftercall import FRAME, LEAD, TAIL, split_adts
    rows = (await store.call("store.query", {"table": "media", "where": {"event_id": event_id, "kind": kind}}))["rows"]
    if not rows:
        return None, 0.0
    m = rows[0]
    chunks, offset = [], 0
    while True:
        _, data = await store.request("media.read", {"id": m["id"], "offset": offset}, timeout=60)
        chunks.append(data)
        offset += len(data)
        if len(data) < (16 << 20):
            break
    aac = b"".join(chunks)
    frames = split_adts(aac)
    per = int(minutes * 60 * RATE / FRAME)
    out = array("f")
    for k0 in range(0, len(frames), per):
        k1 = min(len(frames), k0 + per)
        lo, hi = max(0, k0 - LEAD), min(len(frames), k1 + TAIL)
        start, end = frames[lo][0], frames[hi - 1][0] + frames[hi - 1][1]
        _, pcm = await ios.request("audio.decode", {"format": "aac"}, aac[start:end], timeout=120)
        a = array("f")
        a.frombytes(pcm)
        skip = (k0 - lo) * FRAME
        out.extend(a[skip:skip + (k1 - k0) * FRAME])
    meta = json.loads(m.get("metadata_json") or "{}") if isinstance(m.get("metadata_json"), str) else (m.get("metadata_json") or {})
    return out, float(meta.get("offset", 0.0))
