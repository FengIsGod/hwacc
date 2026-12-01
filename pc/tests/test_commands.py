import json
import select
import shutil
import subprocess
import tempfile
import threading
import time
import unittest
from fractions import Fraction

from yt4klib.commands import config_line, mpv_cmd, muxer_cmd, sender_cmd, stamper_cmd, ytdlp_cmd
from yt4klib.formats import Selection


def sel(fps=Fraction(60), audio="https://media.example/audio"):
    return Selection(
        video_url="https://media.example/video", video_headers={"User-Agent": "UA-test"},
        audio_url=audio, audio_headers={"User-Agent": "UA-test"},
        fps=fps, width=3840, height=2160, hdr=False, title="T",
    )


class CommandsTest(unittest.TestCase):
    def test_sender_cmd(self):
        cmd = sender_cmd(sel(), 12.5)
        self.assertEqual(cmd[0], "ffmpeg")
        self.assertLess(cmd.index("-ss"), cmd.index("-i"))
        self.assertEqual(cmd[cmd.index("-ss") + 1], "12.5")
        self.assertEqual(cmd[cmd.index("-i") + 1], "https://media.example/video")
        self.assertEqual(cmd[cmd.index("-c:v") + 1], "copy")
        self.assertEqual(cmd[cmd.index("-f") + 1], "ivf")
        self.assertEqual(cmd[-1], "pipe:1")
        self.assertIn("User-Agent: UA-test\r\n", cmd[cmd.index("-headers") + 1])

    def test_sender_cmd_without_start_has_no_seek(self):
        self.assertNotIn("-ss", sender_cmd(sel(), 0.0))

    def test_stamper_uses_source_fps(self):
        for fps, text in [(Fraction(30), "30"), (Fraction(60000, 1001), "60000/1001")]:
            with self.subTest(fps=fps):
                cmd = stamper_cmd(fps)
                self.assertEqual(cmd[cmd.index("-framerate") + 1], text)
                self.assertLess(cmd.index("-framerate"), cmd.index("pipe:0"))
                self.assertEqual(cmd[cmd.index("-f") + 1], "hevc")
                self.assertIn(f"setts=ts=N*{fps.denominator}/{fps.numerator}/TB", cmd)
                self.assertEqual(cmd[cmd.index("-f", cmd.index("pipe:0")) + 1], "nut")

    def test_muxer_reads_stamped_video(self):
        cmd = muxer_cmd(sel(), 0.0)
        self.assertEqual(cmd[cmd.index("-f") + 1], "nut")
        self.assertLess(cmd.index("-f"), cmd.index("pipe:0"))
        self.assertNotIn("-framerate", cmd)

    def test_muxer_with_audio(self):
        cmd = muxer_cmd(sel(), 30.0)
        self.assertIn("https://media.example/audio", cmd)
        self.assertEqual(cmd[cmd.index("-ss") + 1], "30.0")
        self.assertLess(cmd.index("-ss"), cmd.index("https://media.example/audio"))
        self.assertIn("1:a", cmd)
        self.assertEqual(cmd[cmd.index("-f", cmd.index("pipe:0")) + 1], "matroska")
        self.assertEqual(cmd[-1], "pipe:1")

    def test_local_inputs_get_no_http_options(self):
        local = Selection(video_url="/tmp/v.ivf", video_headers={"User-Agent": "UA"}, audio_url="/tmp/a.mka",
                          audio_headers={"User-Agent": "UA"}, fps=Fraction(60), width=1, height=1, hdr=False,
                          title="T")
        for cmd in (sender_cmd(local, 0.0), muxer_cmd(local, 0.0)):
            self.assertNotIn("-headers", cmd)
            self.assertNotIn("-reconnect", cmd)

    def test_muxer_without_audio(self):
        for cmd in (muxer_cmd(sel(audio=None), 0.0), muxer_cmd(sel(), 0.0, audio=False)):
            self.assertNotIn("1:a", cmd)
            self.assertNotIn("https://media.example/audio", cmd)

    def test_mpv_cmd_uses_vaapi(self):
        cmd = mpv_cmd("My title")
        self.assertEqual(cmd[0], "mpv")
        self.assertIn("--hwdec=vaapi", cmd)
        # RX 550 + Vulkan cannot import VAAPI frames (no DMA-BUF import): mpv falls back to software.
        self.assertIn("--gpu-api=opengl", cmd)
        self.assertIn("--vo=gpu", cmd)
        self.assertIn("--force-media-title=My title", cmd)
        self.assertEqual(cmd[-1], "-")

    def test_config_line(self):
        line = config_line()
        self.assertTrue(line.endswith(b"\n"))
        self.assertEqual(json.loads(line), {"v": 1, "bitrate": 45000000, "keyint": 120})
        self.assertEqual(json.loads(config_line(bitrate=30_000_000))["bitrate"], 30000000)

    def test_config_line_with_fps(self):
        d = json.loads(config_line(fps=Fraction(60000, 1001)))
        self.assertEqual((d["fps_num"], d["fps_den"]), (60000, 1001))

    def test_http_inputs_reconnect(self):
        for cmd in (sender_cmd(sel(), 0.0), muxer_cmd(sel(), 0.0)):
            self.assertIn("-reconnect", cmd)
            self.assertLess(cmd.index("-reconnect"), cmd.index("-i", cmd.index("-reconnect")))

    def test_ytdlp_cmd(self):
        self.assertEqual(
            ytdlp_cmd("https://youtu.be/x", ["--cookies-from-browser", "firefox"]),
            ["yt-dlp", "-J", "--no-warnings", "--no-playlist", "--cookies-from-browser", "firefox", "https://youtu.be/x"],
        )


if __name__ == "__main__":
    unittest.main()


@unittest.skipUnless(shutil.which("ffmpeg"), "needs ffmpeg")
class MuxStreamingTest(unittest.TestCase):
    """Regression: raw HEVC has no timestamps, so ffmpeg 7 holds the video back until EOF when it is
    muxed with audio. The stamper must make the muxer stream while the phone is still sending."""

    def test_video_flows_through_muxer_before_input_ends(self):
        with tempfile.TemporaryDirectory() as d:
            video, audio = f"{d}/v.hevc", f"{d}/a.mka"
            gen = ["ffmpeg", "-v", "error", "-nostdin", "-y", "-f", "lavfi"]
            subprocess.run([*gen, "-i", "testsrc2=size=320x240:rate=60", "-frames:v", "180",
                            "-c:v", "libx265", "-preset", "ultrafast", "-x265-params", "log-level=none:bframes=0",
                            "-f", "hevc", video], check=True)
            subprocess.run([*gen, "-i", "sine=duration=30", "-c:a", "flac", audio], check=True)
            # ffmpeg probes ~5 MB before it starts (≈1 s of real 4K); Annex B streams concatenate.
            with open(video, "rb") as f:
                clip = f.read()
            payload = clip * (6_000_000 // len(clip) + 1)

            s = sel(fps=Fraction(60), audio=audio)
            stamper = subprocess.Popen(stamper_cmd(s.fps), stdin=subprocess.PIPE, stdout=subprocess.PIPE)
            muxer = subprocess.Popen(muxer_cmd(s, 0.0), stdin=stamper.stdout, stdout=subprocess.PIPE)
            stamper.stdout.close()
            self.addCleanup(lambda: [p.kill() or p.wait() for p in (stamper, muxer)])

            def feed():  # stdin stays open afterwards: the phone is still "sending"
                try:
                    stamper.stdin.write(payload)
                    stamper.stdin.flush()
                except BrokenPipeError:
                    pass
            threading.Thread(target=feed, daemon=True).start()

            out = b""
            deadline = time.time() + 15
            while len(out) < len(payload) // 2 and time.time() < deadline:
                if select.select([muxer.stdout], [], [], 0.5)[0]:
                    out += muxer.stdout.read1(1 << 16)
            self.assertGreaterEqual(len(out), len(payload) // 2,
                                    f"muxer held the video back: {len(out)} of {len(payload)} bytes out")
