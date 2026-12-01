import json
import unittest
from fractions import Fraction

from yt4klib.commands import config_line, mpv_cmd, muxer_cmd, sender_cmd, ytdlp_cmd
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

    def test_muxer_uses_source_fps(self):
        for fps, text in [(Fraction(30), "30"), (Fraction(60000, 1001), "60000/1001")]:
            with self.subTest(fps=fps):
                cmd = muxer_cmd(sel(fps=fps), 0.0)
                self.assertEqual(cmd[cmd.index("-framerate") + 1], text)
                self.assertLess(cmd.index("-framerate"), cmd.index("pipe:0"))

    def test_muxer_with_audio(self):
        cmd = muxer_cmd(sel(), 30.0)
        self.assertIn("https://media.example/audio", cmd)
        self.assertEqual(cmd[cmd.index("-ss") + 1], "30.0")
        self.assertLess(cmd.index("-ss"), cmd.index("https://media.example/audio"))
        self.assertIn("1:a", cmd)
        self.assertEqual(cmd[cmd.index("-f", cmd.index("pipe:0")) + 1], "matroska")
        self.assertEqual(cmd[-1], "pipe:1")

    def test_muxer_without_audio(self):
        for cmd in (muxer_cmd(sel(audio=None), 0.0), muxer_cmd(sel(), 0.0, audio=False)):
            self.assertNotIn("1:a", cmd)
            self.assertNotIn("https://media.example/audio", cmd)

    def test_mpv_cmd_uses_vaapi(self):
        cmd = mpv_cmd("My title")
        self.assertEqual(cmd[0], "mpv")
        self.assertIn("--hwdec=vaapi", cmd)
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
