"""Process plumbing for yt4k: iproxy, health checks, the transcode pipeline, selftest."""
import json
import shutil
import socket
import subprocess
import sys
import threading
import time
import urllib.request
from pathlib import Path

from fractions import Fraction

from .commands import config_line, probe_cmd, ytdlp_cmd
from .formats import Selection
from .hevccount import HevcFrameCounter

APT_HINT = "sudo apt install libusbmuxd-tools libimobiledevice-utils"
YTDLP_CONF = Path.home() / ".config" / "yt4k" / "yt-dlp.conf"
CACHE_DIR = Path.home() / ".cache" / "yt4k"
SELFTEST_URL = "https://github.com/FengIsGod/hwacc/releases/latest/download/selftest-2160p60.ivf"
CHUNK = 1 << 18
# In-band IVF end-of-stream marker (frame size 0, pts -1). usbmuxd/iproxy cannot carry a TCP
# half-close (it becomes a reset), so the PC never shuts down its sending side.
IVF_EOS = b"\x00\x00\x00\x00" + b"\xff" * 8


def _port_open(host: str, port: int) -> bool:
    try:
        socket.create_connection((host, port), timeout=1).close()
        return True
    except OSError:
        return False


def probe_app(host: str, port: int, wait: float = 0.7) -> bool:
    """True if the HWAcc app accepts and holds a connection (iproxy alone closes it at once)."""
    try:
        s = socket.create_connection((host, port), timeout=2)
    except OSError:
        return False
    with s:
        s.settimeout(wait)
        try:
            return s.recv(1) != b""
        except socket.timeout:
            return True
        except OSError:
            return False


def ensure_iproxy(port: int = 5555, host: str = "127.0.0.1") -> subprocess.Popen | None:
    """Start `iproxy PORT:PORT` unless something already listens on the local port."""
    if _port_open(host, port) or shutil.which("iproxy") is None:
        return None
    proc = subprocess.Popen(["iproxy", f"{port}:{port}"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    deadline = time.time() + 3
    while time.time() < deadline and not _port_open(host, port):
        time.sleep(0.1)
    return proc


def check(which=shutil.which, run=subprocess.run, probe=probe_app,
          host: str = "127.0.0.1", port: int = 5555) -> list[str]:
    problems = []
    for tool, hint in [("ffmpeg", "sudo apt install ffmpeg"), ("mpv", "sudo apt install mpv"),
                       ("yt-dlp", "install yt-dlp")]:
        if not which(tool):
            problems.append(f"{tool} not found: {hint}")
    usb = [t for t in ("iproxy", "idevice_id") if not which(t)]
    if usb:
        problems.append(f"{', '.join(usb)} not found: {APT_HINT}")
        return problems
    devices = run(["idevice_id", "-l"], capture_output=True, text=True).stdout.strip()
    if not devices:
        problems.append("No iPhone found: connect the iPhone with USB, unlock it, and tap Trust if asked.")
        return problems
    if not probe(host, port):
        problems.append("HWAcc app not reachable: open the HWAcc app on the iPhone and keep it in the "
                        "foreground with the screen on.")
    return problems


LOG_PORT = 5556


def fetch_log(host: str, port: int = LOG_PORT, timeout: float = 5) -> str:
    """Read the HWAcc app's status + log text (the app closes the connection when done)."""
    chunks = []
    with socket.create_connection((host, port), timeout=timeout) as s:
        while data := s.recv(65536):
            chunks.append(data)
    return b"".join(chunks).decode("utf-8", "replace")


def ytdlp_extra_args(conf: Path = YTDLP_CONF) -> list[str]:
    return ["--config-locations", str(conf)] if conf.exists() else []


def fetch_info(url: str, extra: list[str]) -> dict:
    r = subprocess.run(ytdlp_cmd(url, extra), capture_output=True, text=True)
    if r.returncode != 0:
        lines = [l for l in r.stderr.strip().splitlines() if l.strip()]
        raise RuntimeError(lines[-1] if lines else f"exit code {r.returncode}")
    return json.loads(r.stdout)


def parse_probe(text: str, fallback_fps: Fraction, start: float) -> tuple[Fraction, float]:
    try:
        data = json.loads(text)
    except (ValueError, TypeError):
        return fallback_fps, start
    fps = fallback_fps
    try:
        rate = Fraction((data.get("streams") or [{}])[0].get("r_frame_rate", "0/0"))
        if rate > 0:
            fps = rate
    except (ValueError, ZeroDivisionError):
        pass
    frames = data.get("frames") or []
    try:
        keyframe = float(frames[0]["pts_time"]) if frames else start
    except (KeyError, ValueError):
        keyframe = start
    return fps, keyframe


def probe_video(sel: Selection, start: float, run=subprocess.run) -> tuple[Fraction, float]:
    """Exact frame rate (yt-dlp rounds 59.94 to 60) and the keyframe time a copy-seek lands on,
    so audio can start at the same instant as video."""
    try:
        r = run(probe_cmd(sel, start), capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired):
        return sel.fps, start
    return parse_probe(r.stdout, sel.fps, start)


def _teardown(procs: list[subprocess.Popen], sock: socket.socket) -> None:
    for fn in (lambda: sock.shutdown(socket.SHUT_RDWR), sock.close):
        try:
            fn()
        except OSError:
            pass
    for p in procs:
        if p.poll() is None:
            p.terminate()
    deadline = time.time() + 2
    for p in procs:
        try:
            p.wait(timeout=max(deadline - time.time(), 0.05))
        except subprocess.TimeoutExpired:
            p.kill()
            p.wait()
        for f in (p.stdin, p.stdout):
            if f is not None:
                try:
                    f.close()
                except OSError:
                    pass


def run_pipeline(sender: list[str], muxer: list[str], player: list[str],
                 host: str, port: int, config: bytes, stall_timeout: float = 10.0) -> int:
    """sender (IVF) → phone → muxer (HEVC + audio → mkv) → player.
    Returns the player's exit code; 2 if the phone closed or stopped responding; 3 if the video
    download failed; 130 on Ctrl-C."""
    sock = socket.create_connection((host, port), timeout=5)
    sock.settimeout(None)
    procs: list[subprocess.Popen] = []
    try:
        sender_p = subprocess.Popen(sender, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE)
        procs.append(sender_p)
        muxer_p = subprocess.Popen(muxer, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        procs.append(muxer_p)
        player_p = subprocess.Popen(player, stdin=muxer_p.stdout)
        procs.append(player_p)
        muxer_p.stdout.close()  # the player owns it now
        sock.sendall(config)

        state = {"early": False, "uploaded": False, "sender_failed": False,
                 "send_since": None, "recv_since": None}

        def upload() -> None:
            sent = 0
            try:
                while chunk := sender_p.stdout.read1(CHUNK):
                    state["send_since"] = time.monotonic()
                    sock.sendall(chunk)
                    state["send_since"] = None
                    sent += len(chunk)
                if sender_p.wait() != 0 and sent < 32:
                    state["sender_failed"] = True  # nothing (not even an IVF header) to flush
                    return
                sock.sendall(IVF_EOS)
                state["uploaded"] = True
            except OSError:
                state["early"] = True

        def download() -> None:
            try:
                while True:
                    state["recv_since"] = time.monotonic()
                    data = sock.recv(CHUNK)
                    state["recv_since"] = None
                    if not data:
                        break
                    muxer_p.stdin.write(data)  # blocks while mpv is paused: that is not a stall
                if not state["uploaded"]:
                    state["early"] = True
            except BrokenPipeError:
                pass  # muxer/player already gone
            except OSError:
                state["early"] = True
            finally:
                try:
                    muxer_p.stdin.close()
                except OSError:
                    pass

        for fn in (upload, download):
            threading.Thread(target=fn, daemon=True).start()

        while True:
            if state["sender_failed"]:
                print(f"yt4k: video download failed (ffmpeg exit {sender_p.returncode})", file=sys.stderr)
                return 3
            if state["early"]:
                print("yt4k: phone closed the connection (is the HWAcc app still open in the foreground?)",
                      file=sys.stderr)
                return 2
            now = time.monotonic()
            s, r = state["send_since"], state["recv_since"]
            if s is not None and r is not None and now - s > stall_timeout and now - r > stall_timeout:
                print("yt4k: phone stopped responding (HWAcc app in the background or frozen?)", file=sys.stderr)
                return 2
            rc = player_p.poll()
            if rc is not None:
                sender_rc = sender_p.poll()
                if sender_rc not in (None, 0):
                    print(f"yt4k: video download failed (ffmpeg exit {sender_rc}); playback ended early",
                          file=sys.stderr)
                    return 3
                return rc
            time.sleep(0.1)
    except KeyboardInterrupt:
        return 130
    finally:
        _teardown(procs, sock)


def selftest(host: str, port: int, clip: Path | None = None, expected_frames: int = 600,
             min_fps: float = 60.0, bitrate: int = 45_000_000) -> int:
    """Send a known AV1 clip through the phone, count the HEVC pictures that come back."""
    if clip is None:
        clip = CACHE_DIR / "selftest-2160p60.ivf"
        if not clip.exists():
            print(f"yt4k: downloading selftest clip to {clip} …")
            clip.parent.mkdir(parents=True, exist_ok=True)
            tmp = clip.with_suffix(".part")
            urllib.request.urlretrieve(SELFTEST_URL, tmp)
            tmp.rename(clip)

    sock = socket.create_connection((host, port), timeout=5)
    sock.settimeout(None)
    counter = HevcFrameCounter()
    received = 0
    started = time.monotonic()

    def upload() -> None:
        try:
            sock.sendall(config_line(bitrate=bitrate))
            with open(clip, "rb") as f:
                while chunk := f.read(CHUNK):
                    sock.sendall(chunk)
            sock.sendall(IVF_EOS)
        except OSError:
            pass

    threading.Thread(target=upload, daemon=True).start()
    try:
        while data := sock.recv(CHUNK):
            received += len(data)
            counter.feed(data)
    finally:
        sock.close()
    elapsed = max(time.monotonic() - started, 1e-6)
    fps = counter.frames / elapsed
    ok = counter.frames == expected_frames and fps >= min_fps
    print(f"selftest: {counter.frames}/{expected_frames} frames in {elapsed:.1f} s = {fps:.1f} fps, "
          f"{received * 8 / elapsed / 1e6:.1f} Mbps HEVC — {'PASS' if ok else 'FAIL'}")
    if counter.frames != expected_frames:
        print("  frames are missing: check the log in the HWAcc app")
    elif fps < min_fps:
        print(f"  slower than {min_fps:.0f} fps: 4K60 will stutter (check the app's thermal state)")
    return 0 if ok else 1
