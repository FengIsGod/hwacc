import unittest

from yt4klib.hevccount import HevcFrameCounter

SC = b"\x00\x00\x00\x01"
VPS = SC + b"\x40\x01\x0c"                 # NAL type 32, not a picture
IDR_FIRST = SC + b"\x26\x01\x80\x11"       # type 19 (IDR_W_RADL), first_slice_segment_in_pic_flag=1
TRAIL_FIRST = SC + b"\x02\x01\xc4\x22"     # type 1 (TRAIL_R), first slice
TRAIL_SECOND_SLICE = b"\x00\x00\x01" + b"\x02\x01\x40\x33"  # same picture, first_slice=0, 3-byte start code


class HevcFrameCounterTest(unittest.TestCase):
    STREAM = VPS + IDR_FIRST + TRAIL_FIRST + TRAIL_SECOND_SLICE + TRAIL_FIRST

    def test_counts_pictures_not_nals(self):
        c = HevcFrameCounter()
        c.feed(self.STREAM)
        self.assertEqual(c.frames, 3)

    def test_byte_by_byte_matches(self):
        c = HevcFrameCounter()
        for b in self.STREAM:
            c.feed(bytes([b]))
        self.assertEqual(c.frames, 3)


if __name__ == "__main__":
    unittest.main()
