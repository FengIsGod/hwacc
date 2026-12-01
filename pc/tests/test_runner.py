import io
import json
import os
import pathlib
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import unittest
import uuid
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock

from fractions import Fraction

from yt4klib import cli, runner
from yt4klib.formats import Selection

ROOT = pathlib.Path(__file__).resolve().parents[2]
FIXTURE = ROOT / "HWCore" / "Tests" / "HWCoreTests" / "Fixtures" / "av1_8bit.ivf"
FAKE_PHONE = ROOT / "pc" / "fake_phone.py"
HAVE_FFMPEG = shutil.which("ffmpeg") is not None and FIXTURE.exists()


def free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def stop(proc):
    proc.kill()
    proc.wait()


def start_fake_phone(*extra):
    port = free_port()
    proc = subprocess.Popen([sys.executable, str(FAKE_PHONE), "--port", str(port), *extra])
    deadline = time.time() + 10
    while time.time() < deadline:
        try:
            socket.create_connection(("127.0.0.1", port), timeout=0.2).close()
            # that probe connection was a session; give the fake phone a moment to reset
            time.sleep(0.3)
            return proc, port
        except OSError:
            time.sleep(0.1)
    proc.kill()
    raise RuntimeError("fake phone did not start")


class CheckTest(unittest.TestCase):
    def test_check_reports_missing_iproxy(self):
        which = lambda name: None if name in ("iproxy", "idevice_id") else f"/usr/bin/{name}"
        problems = runner.check(which=which, run=mock.Mock(), probe=lambda h, p: True)
        text = "\n".join(problems)
        self.assertIn("iproxy", text)
        self.assertIn("sudo apt install libusbmuxd-tools libimobiledevice-utils", text)

    def test_check_reports_no_device(self):
        run = mock.Mock(return_value=subprocess.CompletedProcess([], 0, stdout="", stderr=""))
        problems = runner.check(which=lambda n: f"/usr/bin/{n}", run=run, probe=lambda h, p: True)
        self.assertIn("connect the iPhone", "\n".join(problems))

    def test_check_reports_app_not_reachable(self):
        run = mock.Mock(return_value=subprocess.CompletedProcess([], 0, stdout="00008150-ABC\n", stderr=""))
        problems = runner.check(which=lambda n: f"/usr/bin/{n}", run=run, probe=lambda h, p: False)
        self.assertIn("open the HWAcc app", "\n".join(problems))

    def test_check_ok(self):
        run = mock.Mock(return_value=subprocess.CompletedProcess([], 0, stdout="00008150-ABC\n", stderr=""))
        self.assertEqual(runner.check(which=lambda n: f"/usr/bin/{n}", run=run, probe=lambda h, p: True), [])


class YtdlpConfigTest(unittest.TestCase):
    def test_uses_config_file_when_present(self):
        with tempfile.TemporaryDirectory() as d:
            conf = pathlib.Path(d) / "yt-dlp.conf"
            self.assertEqual(runner.ytdlp_extra_args(conf), [])
            conf.write_text("--cookies-from-browser firefox\n")
            self.assertEqual(runner.ytdlp_extra_args(conf), ["--config-locations", str(conf)])


class ProbeParseTest(unittest.TestCase):
    def test_parse_probe(self):
        text = json.dumps({"frames": [{"pts_time": "12.012000"}], "streams": [{"r_frame_rate": "60000/1001"}]})
        self.assertEqual(runner.parse_probe(text, Fraction(60), 12.5), (Fraction(60000, 1001), 12.012))

    def test_parse_probe_falls_back(self):
        text = json.dumps({"frames": [], "streams": [{"r_frame_rate": "0/0"}]})
        self.assertEqual(runner.parse_probe(text, Fraction(60), 12.5), (Fraction(60), 12.5))
        self.assertEqual(runner.parse_probe("not json", Fraction(30), 0.0), (Fraction(30), 0.0))


class FetchLogTest(unittest.TestCase):
    def test_fetch_log_reads_until_close(self):
        srv = socket.socket()
        srv.bind(("127.0.0.1", 0))
        srv.listen(1)
        port = srv.getsockname()[1]

        def serve():
            conn, _ = srv.accept()
            with conn:
                conn.sendall("State: Transcoding\n".encode())
                conn.sendall("12:00:01 ERROR: boom\n".encode())
            srv.close()

        import threading
        threading.Thread(target=serve, daemon=True).start()
        self.assertEqual(runner.fetch_log("127.0.0.1", port), "State: Transcoding\n12:00:01 ERROR: boom\n")

    def test_fetch_log_unreachable(self):
        with self.assertRaises(OSError):
            runner.fetch_log("127.0.0.1", free_port(), timeout=1)


class CliTest(unittest.TestCase):
    def test_no_av1_prints_message_without_traceback(self):
        info = {"title": "x", "formats": [{"format_id": "299", "vcodec": "avc1.64002a", "acodec": "none",
                                           "height": 1080, "fps": 60, "url": "u"}]}
        out, err = io.StringIO(), io.StringIO()
        with mock.patch.object(runner, "fetch_info", return_value=info), \
             mock.patch.object(runner, "check", return_value=[]), \
             mock.patch.object(runner, "ensure_iproxy", return_value=None), \
             redirect_stdout(out), redirect_stderr(err):
            rc = cli.main(["https://youtu.be/x"])
        self.assertEqual(rc, 1)
        self.assertIn("no AV1", out.getvalue() + err.getvalue())
        self.assertNotIn("Traceback", out.getvalue() + err.getvalue())

    def test_bad_start_time(self):
        err = io.StringIO()
        with redirect_stderr(err), redirect_stdout(io.StringIO()):
            rc = cli.main(["https://youtu.be/x", "1:75"])
        self.assertEqual(rc, 2)
        self.assertIn("bad start time", err.getvalue())


@unittest.skipUnless(HAVE_FFMPEG, "needs ffmpeg and fixtures (scripts/make-fixtures.sh)")
class PipelineTest(unittest.TestCase):
    def test_pipeline_roundtrip_with_fake_phone(self):
        phone, port = start_fake_phone()
        self.addCleanup(stop, phone)
        with tempfile.TemporaryDirectory() as d:
            out = pathlib.Path(d) / "out.mkv"
            sender = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-i", str(FIXTURE),
                      "-c:v", "copy", "-f", "ivf", "pipe:1"]
            muxer = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "hevc", "-framerate", "60",
                     "-i", "pipe:0", "-c", "copy", "-f", "matroska", "pipe:1"]
            player = ["sh", "-c", f"cat > '{out}'"]
            rc = runner.run_pipeline(sender, muxer, player, "127.0.0.1", port, b'{"v":1}\n')
            self.assertEqual(rc, 0)
            probe = subprocess.run(["ffprobe", "-v", "error", "-count_frames", "-select_streams", "v:0",
                                    "-show_entries", "stream=codec_name,nb_read_frames", "-of", "json", str(out)],
                                   capture_output=True, text=True, check=True)
            stream = json.loads(probe.stdout)["streams"][0]
            self.assertEqual(stream["codec_name"], "hevc")
            self.assertEqual(int(stream["nb_read_frames"]), 10)

    def test_fake_phone_early_close_tears_down(self):
        phone, port = start_fake_phone("--close-after", "100")
        self.addCleanup(stop, phone)
        marker = f"yt4ktest-{uuid.uuid4().hex}"
        sender = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-re", "-f", "lavfi",
                  "-i", "testsrc2=size=128x72:rate=60", "-c:v", "libsvtav1", "-preset", "12",
                  "-metadata", f"comment={marker}", "-f", "ivf", "pipe:1"]
        muxer = ["sh", "-c", "cat > /dev/null", marker]
        player = ["sh", "-c", "cat > /dev/null", marker]
        err = io.StringIO()
        started = time.time()
        with redirect_stderr(err):
            rc = runner.run_pipeline(sender, muxer, player, "127.0.0.1", port, b'{"v":1}\n')
        self.assertEqual(rc, 2)
        self.assertLess(time.time() - started, 5)
        self.assertIn("phone closed the connection", err.getvalue())
        time.sleep(0.3)
        alive = subprocess.run(["pgrep", "-f", marker], capture_output=True, text=True).stdout.strip()
        self.assertEqual(alive, "", "child processes left running")

    def test_silent_phone_is_detected(self):
        phone, port = start_fake_phone("--hang-after", "1000")
        self.addCleanup(stop, phone)
        marker = f"yt4ktest-{uuid.uuid4().hex}"
        sender = ["sh", "-c", "cat /dev/zero", marker]
        cat = ["sh", "-c", "cat > /dev/null", marker]
        err = io.StringIO()
        started = time.time()
        with redirect_stderr(err):
            rc = runner.run_pipeline(sender, cat, cat, "127.0.0.1", port, b'{"v":1}\n', stall_timeout=1.5)
        self.assertEqual(rc, 2)
        self.assertLess(time.time() - started, 6)
        self.assertIn("phone stopped responding", err.getvalue())

    def test_sender_failure_is_reported(self):
        phone, port = start_fake_phone()
        self.addCleanup(stop, phone)
        err = io.StringIO()
        with redirect_stderr(err):
            rc = runner.run_pipeline(["sh", "-c", "exit 3"], ["cat"], ["sh", "-c", "cat > /dev/null"],
                                     "127.0.0.1", port, b'{"v":1}\n')
        self.assertEqual(rc, 3)
        self.assertIn("video download failed", err.getvalue())

    def test_probe_video_reads_exact_rate_and_keyframe(self):
        sel = Selection(video_url=str(FIXTURE), video_headers={}, audio_url=None, audio_headers={},
                        fps=Fraction(30), width=128, height=72, hdr=False)
        fps, keyframe = runner.probe_video(sel, 0.0)
        self.assertEqual(fps, Fraction(60))
        self.assertEqual(keyframe, 0.0)
        fps, keyframe = runner.probe_video(sel, 0.12)
        self.assertLessEqual(keyframe, 0.12)
        self.assertIn(round(keyframe * 60), (0, 5))


@unittest.skipUnless(HAVE_FFMPEG, "needs ffmpeg and fixtures (scripts/make-fixtures.sh)")
class SelftestTest(unittest.TestCase):
    def test_selftest_counts_frames_through_fake_phone(self):
        phone, port = start_fake_phone()
        self.addCleanup(stop, phone)
        out = io.StringIO()
        with redirect_stdout(out):
            rc = runner.selftest("127.0.0.1", port, clip=FIXTURE, expected_frames=10, min_fps=0)
        self.assertEqual(rc, 0, out.getvalue())
        self.assertIn("10/10 frames", out.getvalue())


if __name__ == "__main__":
    unittest.main()
