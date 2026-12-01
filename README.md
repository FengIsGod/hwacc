# hwacc

Watch 4K60 YouTube in mpv on a PC whose GPU can only decode H.264/HEVC,
by using an iPhone (A17 Pro or newer) as a real-time hardware AV1 → HEVC
transcoder over USB.

- `HWCore/` — platform-independent Swift parsing code (tested on Linux in CI)
- `App/` — the iOS app `HWAcc` (built into an unsigned IPA by GitHub Actions)
- `pc/` — the PC tool `yt4k`

Setup and usage: see below (filled in for v0.1.0).
