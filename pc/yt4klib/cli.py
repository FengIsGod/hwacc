"""yt4k — play YouTube AV1 4K60 in mpv via the HWAcc iPhone transcoder."""
import argparse
import dataclasses
import sys

from . import runner
from .commands import config_line, mpv_cmd, muxer_cmd, sender_cmd
from .formats import NoAV1Error, select_formats
from .timeparse import parse_start


def _parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(
        prog="yt4k", description="Play YouTube AV1 (up to 4K60) in mpv, transcoded to HEVC by the iPhone.")
    ap.add_argument("url", nargs="?", help="YouTube URL")
    ap.add_argument("start", nargs="?", help="start time: SS, MM:SS or HH:MM:SS")
    ap.add_argument("--hdr", action="store_true", help="prefer HDR formats")
    ap.add_argument("--bitrate", type=int, default=45, help="HEVC bitrate in Mbps (default 45)")
    ap.add_argument("--max-height", type=int, default=2160, help="highest resolution to pick (default 2160)")
    ap.add_argument("--check", action="store_true", help="check tools, USB and the app")
    ap.add_argument("--selftest", action="store_true", help="measure the iPhone with a 4K60 test clip")
    ap.add_argument("--log", action="store_true", help="print the HWAcc app's status and log")
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=5555)
    return ap


def main(argv: list[str] | None = None) -> int:
    ap = _parser()
    args = ap.parse_args(argv)
    if args.log:
        proxy = runner.ensure_iproxy(runner.LOG_PORT, args.host) if args.host in ("127.0.0.1", "localhost") else None
        try:
            print(runner.fetch_log(args.host, runner.LOG_PORT), end="")
            return 0
        except OSError as e:
            print(f"yt4k: cannot read the app log ({e}): is HWAcc open and the iPhone connected?", file=sys.stderr)
            return 1
        finally:
            if proxy is not None:
                proxy.terminate()
    if not (args.check or args.selftest or args.url):
        ap.print_usage(sys.stderr)
        return 2
    try:
        start = parse_start(args.start)
    except ValueError as e:
        print(f"yt4k: {e}", file=sys.stderr)
        return 2

    iproxy = None
    try:
        if args.host in ("127.0.0.1", "localhost"):
            iproxy = runner.ensure_iproxy(args.port, args.host)
        problems = runner.check(host=args.host, port=args.port)
        if args.check:
            for p in problems:
                print(f"✗ {p}")
            if not problems:
                print("✓ all good: tools installed, iPhone connected, HWAcc app reachable")
            return 1 if problems else 0
        if problems:
            for p in problems:
                print(f"yt4k: {p}", file=sys.stderr)
            return 1
        if args.selftest:
            return runner.selftest(args.host, args.port, bitrate=args.bitrate * 1_000_000)

        print("yt4k: asking yt-dlp for formats …")
        try:
            info = runner.fetch_info(args.url, runner.ytdlp_extra_args())
        except RuntimeError as e:
            print(f"yt4k: yt-dlp failed: {e}", file=sys.stderr)
            return 1
        try:
            sel = select_formats(info, want_hdr=args.hdr, max_height=args.max_height)
        except NoAV1Error as e:
            print(f"yt4k: {e}", file=sys.stderr)
            return 1
        fps, keyframe = runner.probe_video(sel, start)
        sel = dataclasses.replace(sel, fps=fps)
        print(f"yt4k: {sel.title} — AV1 {sel.width}x{sel.height} @ {float(sel.fps):.3f} fps "
              f"{'HDR' if sel.hdr else 'SDR'}, audio {'yes' if sel.audio_url else 'none'}")
        if start > 0 and abs(keyframe - start) > 0.01:
            print(f"yt4k: starting at the keyframe at {keyframe:.2f} s")
        config = config_line(bitrate=args.bitrate * 1_000_000, fps=sel.fps)
        return runner.run_pipeline(sender_cmd(sel, keyframe), muxer_cmd(sel, keyframe), mpv_cmd(sel.title),
                                   args.host, args.port, config)
    finally:
        if iproxy is not None:
            iproxy.terminate()
