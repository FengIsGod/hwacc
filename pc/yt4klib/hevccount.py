"""Count HEVC pictures in an Annex B byte stream without decoding it."""


class HevcFrameCounter:
    """A picture starts at a VCL NAL (type < 32) whose first_slice_segment_in_pic_flag is 1."""

    def __init__(self) -> None:
        self.frames = 0
        self._buf = b""

    def feed(self, data: bytes) -> None:
        buf = self._buf + data
        pos = 0
        keep = max(len(buf) - 2, 0)  # a start code may straddle the next chunk
        while True:
            i = buf.find(b"\x00\x00\x01", pos)
            if i < 0:
                break
            if i + 5 >= len(buf):
                keep = i  # header bytes not here yet
                break
            nal_type = (buf[i + 3] >> 1) & 0x3F
            if nal_type < 32 and buf[i + 5] & 0x80:
                self.frames += 1
            pos = i + 3
            keep = max(len(buf) - 2, pos)
        self._buf = buf[keep:]
