"""Build the external command lines yt4k runs."""
import json

from .formats import Selection

FFMPEG = ["ffmpeg", "-hide_banner", "-nostdin", "-loglevel", "warning"]


def _headers(h: dict[str, str]) -> list[str]:
    if not h:
        return []
    return ["-headers", "".join(f"{k}: {v}\r\n" for k, v in h.items())]


def _seek(start: float) -> list[str]:
    return ["-ss", str(start)] if start > 0 else []


def ytdlp_cmd(url: str, extra: list[str]) -> list[str]:
    return ["yt-dlp", "-J", "--no-warnings", "--no-playlist", *extra, url]


def sender_cmd(sel: Selection, start: float) -> list[str]:
    """AV1 video stream → raw IVF on stdout (no re-encoding)."""
    return [*FFMPEG, *_headers(sel.video_headers), *_seek(start), "-i", sel.video_url,
            "-map", "0:v:0", "-c:v", "copy", "-f", "ivf", "pipe:1"]


def muxer_cmd(sel: Selection, start: float, audio: bool = True) -> list[str]:
    """HEVC Annex B from the phone on stdin + audio → Matroska on stdout."""
    use_audio = audio and sel.audio_url is not None
    cmd = [*FFMPEG, "-f", "hevc", "-framerate", str(sel.fps), "-i", "pipe:0"]
    if use_audio:
        cmd += [*_headers(sel.audio_headers), *_seek(start), "-i", sel.audio_url]
    cmd += ["-map", "0:v"]
    if use_audio:
        cmd += ["-map", "1:a"]
    return cmd + ["-c", "copy", "-f", "matroska", "pipe:1"]


def mpv_cmd(title: str) -> list[str]:
    return ["mpv", "--hwdec=vaapi", "--cache=yes", "--demuxer-max-bytes=256MiB",
            f"--force-media-title={title}", "-"]


def config_line(bitrate: int = 45_000_000, keyint: int = 120) -> bytes:
    return (json.dumps({"v": 1, "bitrate": bitrate, "keyint": keyint}) + "\n").encode()
