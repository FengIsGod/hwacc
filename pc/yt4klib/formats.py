"""Choose the AV1 video and audio formats from `yt-dlp -J` output."""
from dataclasses import dataclass, field
from fractions import Fraction


class NoAV1Error(Exception):
    pass


@dataclass(frozen=True)
class Selection:
    video_url: str
    video_headers: dict[str, str]
    audio_url: str | None
    audio_headers: dict[str, str]
    fps: Fraction
    width: int
    height: int
    hdr: bool
    title: str = field(default="")


_NTSC = {29.97: Fraction(30000, 1001), 59.94: Fraction(60000, 1001), 23.976: Fraction(24000, 1001),
         119.88: Fraction(120000, 1001)}


def exact_fps(fps: float | None) -> Fraction:
    if not fps:
        raise ValueError("video format has no frame rate")
    for approx, exact in _NTSC.items():
        if abs(fps - approx) < 0.01:
            return exact
    return Fraction(round(fps))


def _is_hdr(f: dict) -> bool:
    return (f.get("dynamic_range") or "SDR") != "SDR"


def select_formats(info: dict, want_hdr: bool, max_height: int = 2160) -> Selection:
    formats = info.get("formats") or []
    videos = [f for f in formats
              if (f.get("vcodec") or "").startswith("av01") and (f.get("height") or 0) <= max_height
              and f.get("url")]
    if not videos:
        raise NoAV1Error(
            "This video has no AV1 format up to "
            f"{max_height}p, so the iPhone can't help. Play it with plain mpv (H.264) instead.")

    def video_key(f):
        return (f.get("height") or 0, _is_hdr(f) == want_hdr, f.get("fps") or 0, f.get("tbr") or 0)

    video = max(videos, key=video_key)

    audios = [f for f in formats if (f.get("vcodec") or "none") == "none"
              and (f.get("acodec") or "none") != "none" and f.get("url")]
    # "-drc" variants are YouTube's dynamic-range-compressed audio; prefer the original.
    # language_preference 10 marks the original track; dubbed/auto-dubbed tracks rank lower.
    audio = max(audios, key=lambda f: (f.get("language_preference") or -1,
                                       not str(f.get("format_id", "")).endswith("-drc"),
                                       (f.get("acodec") or "") == "opus", f.get("abr") or 0), default=None)

    return Selection(
        video_url=video["url"],
        video_headers=dict(video.get("http_headers") or {}),
        audio_url=audio["url"] if audio else None,
        audio_headers=dict(audio.get("http_headers") or {}) if audio else {},
        fps=exact_fps(video.get("fps")),
        width=video.get("width") or 0,
        height=video.get("height") or 0,
        hdr=_is_hdr(video),
        title=info.get("title") or "",
    )
