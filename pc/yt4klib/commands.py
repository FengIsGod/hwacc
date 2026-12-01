"""Build the external command lines yt4k runs."""
import json
from fractions import Fraction

from .formats import Selection

FFMPEG = ["ffmpeg", "-hide_banner", "-nostdin", "-loglevel", "warning"]


def _headers(h: dict[str, str], url: str | None) -> list[str]:
    """HTTP headers (ffmpeg rejects -headers for local files)."""
    if not h or not url or not url.startswith(("http://", "https://")):
        return []
    return ["-headers", "".join(f"{k}: {v}\r\n" for k, v in h.items())]


def _net(url: str | None) -> list[str]:
    """Reconnect options for HTTP inputs (googlevideo drops idle or long connections)."""
    if not url or not url.startswith(("http://", "https://")):
        return []
    return ["-reconnect", "1", "-reconnect_streamed", "1", "-reconnect_on_network_error", "1",
            "-reconnect_delay_max", "5"]


def _seek(start: float) -> list[str]:
    return ["-ss", str(start)] if start > 0 else []


def ytdlp_cmd(url: str, extra: list[str]) -> list[str]:
    return ["yt-dlp", "-J", "--no-warnings", "--no-playlist", *extra, url]


def sender_cmd(sel: Selection, start: float) -> list[str]:
    """AV1 video stream → raw IVF on stdout (no re-encoding)."""
    return [*FFMPEG, *_net(sel.video_url), *_headers(sel.video_headers, sel.video_url), *_seek(start),
            "-i", sel.video_url,
            "-map", "0:v:0", "-c:v", "copy", "-f", "ivf", "pipe:1"]


def stamper_cmd(fps: Fraction) -> list[str]:
    """HEVC Annex B from the phone → NUT with a timestamp on every frame.

    Raw HEVC carries no timestamps. Muxed directly with audio, ffmpeg 7's scheduler cannot order
    the video against the audio and holds all video back until the phone closes. The phone never
    reorders frames, so frame N is shown (and decoded) at N / fps."""
    return [*FFMPEG, "-f", "hevc", "-framerate", str(fps), "-i", "pipe:0", "-map", "0:v", "-c", "copy",
            "-bsf:v", f"setts=ts=N*{fps.denominator}/{fps.numerator}/TB", "-f", "nut", "pipe:1"]


def muxer_cmd(sel: Selection, start: float, audio: bool = True) -> list[str]:
    """Timestamped video from the stamper on stdin + audio → Matroska on stdout."""
    use_audio = audio and sel.audio_url is not None
    cmd = [*FFMPEG, "-f", "nut", "-i", "pipe:0"]
    if use_audio:
        cmd += [*_net(sel.audio_url), *_headers(sel.audio_headers, sel.audio_url), *_seek(start), "-i", sel.audio_url]
    cmd += ["-map", "0:v"]
    if use_audio:
        cmd += ["-map", "1:a"]
    return cmd + ["-c", "copy", "-f", "matroska", "pipe:1"]


def mpv_cmd(title: str) -> list[str]:
    # mpv's default Vulkan renderer cannot import VAAPI frames on the RX 550 (no DMA-BUF import), so
    # it silently falls back to software decoding. OpenGL (EGL) imports them zero-copy; vaapi-copy
    # is far too slow for 4K60.
    return ["mpv", "--hwdec=vaapi", "--vo=gpu", "--gpu-api=opengl", "--cache=yes", "--demuxer-max-bytes=256MiB",
            f"--force-media-title={title}", "-"]


def probe_cmd(sel: Selection, start: float) -> list[str]:
    """ffprobe: exact frame rate + time of the keyframe a stream-copy seek to `start` lands on."""
    return ["ffprobe", "-v", "error", *_net(sel.video_url), *_headers(sel.video_headers, sel.video_url),
            "-select_streams", "v:0", "-read_intervals", f"{start}%+#1", "-skip_frame", "nokey",
            "-show_entries", "stream=r_frame_rate:frame=pts_time", "-of", "json", sel.video_url]


def config_line(bitrate: int = 45_000_000, keyint: int = 120, fps: Fraction | None = None) -> bytes:
    d = {"v": 1, "bitrate": bitrate, "keyint": keyint}
    if fps is not None:
        d["fps_num"], d["fps_den"] = fps.numerator, fps.denominator
    return (json.dumps(d) + "\n").encode()
