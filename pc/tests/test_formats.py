import copy
import json
import pathlib
import unittest
from fractions import Fraction

from yt4klib.formats import NoAV1Error, select_formats

INFO = json.loads((pathlib.Path(__file__).parent / "fixtures" / "info_sample.json").read_text())


def info_without(*format_ids):
    info = copy.deepcopy(INFO)
    info["formats"] = [f for f in info["formats"] if f["format_id"] not in format_ids]
    return info


class SelectFormatsTest(unittest.TestCase):
    def test_selects_av1_2160p60_sdr(self):
        sel = select_formats(INFO, want_hdr=False)
        self.assertEqual(sel.video_url, "https://media.example/v-401")
        self.assertEqual((sel.width, sel.height), (3840, 2160))
        self.assertEqual(sel.fps, Fraction(60))
        self.assertFalse(sel.hdr)
        self.assertEqual(sel.video_headers, {"User-Agent": "UA-test", "Accept": "*/*"})

    def test_hdr_preference(self):
        sel = select_formats(INFO, want_hdr=True)
        self.assertEqual(sel.video_url, "https://media.example/v-701")
        self.assertTrue(sel.hdr)

    def test_hdr_falls_back_to_sdr(self):
        sel = select_formats(info_without("701"), want_hdr=True)
        self.assertEqual(sel.video_url, "https://media.example/v-401")
        self.assertFalse(sel.hdr)

    def test_max_height(self):
        sel = select_formats(INFO, want_hdr=False, max_height=1440)
        self.assertEqual(sel.video_url, "https://media.example/v-400")

    def test_no_av1_raises(self):
        with self.assertRaises(NoAV1Error) as ctx:
            select_formats(info_without("400", "401", "701"), want_hdr=False)
        self.assertIn("no AV1", str(ctx.exception))

    def test_prefers_opus(self):
        self.assertEqual(select_formats(INFO, want_hdr=False).audio_url, "https://media.example/audio-251")
        self.assertEqual(select_formats(info_without("251"), want_hdr=False).audio_url,
                         "https://media.example/audio-140")

    def test_prefers_original_language_audio(self):
        info = copy.deepcopy(INFO)
        for f in info["formats"]:
            if f["format_id"] == "251":
                f["language_preference"] = -1  # auto-dubbed track
            if f["format_id"] == "140":
                f["language_preference"] = 10  # original
        self.assertEqual(select_formats(info, want_hdr=False).audio_url, "https://media.example/audio-140")

    def test_no_audio_is_none(self):
        self.assertIsNone(select_formats(info_without("251", "140"), want_hdr=False).audio_url)

    def test_ntsc_fps_is_exact(self):
        info = copy.deepcopy(INFO)
        for f in info["formats"]:
            if f["format_id"] == "401":
                f["fps"] = 59.94
        self.assertEqual(select_formats(info, want_hdr=False).fps, Fraction(60000, 1001))


if __name__ == "__main__":
    unittest.main()


REAL = json.loads((pathlib.Path(__file__).parent / "fixtures" / "info_real_hdr.json").read_text())


class RealHDRVideoTest(unittest.TestCase):
    """Trimmed real `yt-dlp -J` output of an HDR video: AV1 only exists as HDR10."""

    def test_hdr_only_av1_is_used_even_when_sdr_preferred(self):
        sel = select_formats(REAL, want_hdr=False)
        self.assertEqual(sel.video_url, "https://media.example/701")
        self.assertTrue(sel.hdr)
        self.assertEqual(sel.height, 2160)

    def test_skips_drc_audio(self):
        self.assertEqual(select_formats(REAL, want_hdr=False).audio_url, "https://media.example/251")
