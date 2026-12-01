import unittest

from yt4klib.timeparse import parse_start


class ParseStartTest(unittest.TestCase):
    def test_none_is_zero(self):
        self.assertEqual(parse_start(None), 0.0)

    def test_seconds(self):
        self.assertEqual(parse_start("90"), 90.0)
        self.assertEqual(parse_start("12.5"), 12.5)

    def test_minutes_seconds(self):
        self.assertEqual(parse_start("1:30"), 90.0)

    def test_hours_minutes_seconds(self):
        self.assertEqual(parse_start("1:02:03"), 3723.0)

    def test_rejects_bad_values(self):
        for bad in ["1:75", "abc", "-5", "1:2:3:4", ""]:
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                parse_start(bad)


if __name__ == "__main__":
    unittest.main()
