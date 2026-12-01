# hwacc

Watch **4K60 YouTube** in mpv on a PC whose GPU can only decode H.264/HEVC
(e.g. AMD RX 550), by using an **iPhone with an A17 Pro or newer** (iPhone 15 Pro,
16 / 17 series, iPhone Air) as a real-time hardware **AV1 → HEVC** transcoder over USB.

```
PC: yt-dlp → ffmpeg (copy AV1) ──usbmuxd──▶ iPhone: VideoToolbox AV1 decode → HEVC encode (zero-copy)
PC: ffmpeg (HEVC + audio → mkv) ◀──USB── ┘   →  mpv --hwdec=vaapi
```

- `App/` — the iOS app **HWAcc** (built into an unsigned IPA by GitHub Actions)
- `HWCore/` — platform-independent Swift parsing code (IVF, AV1 headers, Annex B), unit-tested in CI
- `pc/` — the PC tool **yt4k** (Python 3, standard library only)

## Setup

1. **PC packages** (Debian/Ubuntu):
   ```sh
   sudo apt install usbmuxd ffmpeg mpv
   ```
   plus a recent [yt-dlp](https://github.com/yt-dlp/yt-dlp) (and [deno](https://deno.com) for YouTube).
2. **iPhone app:** download `HWAcc.ipa` from the
   [latest release](https://github.com/FengIsGod/hwacc/releases/latest) and sideload it with
   SideStore, AltStore or Sideloadly. With a free Apple ID it must be re-signed every 7 days.
3. **yt4k:**
   ```sh
   pc/install.sh            # links ~/.local/bin/yt4k, creates ~/.config/yt4k/yt-dlp.conf
   ```
   Edit `~/.config/yt4k/yt-dlp.conf` and add your options, e.g. `--cookies-from-browser firefox`
   and `--js-runtimes deno`.

## First run

1. Connect the iPhone with USB, unlock it, tap **Trust**.
2. Open **HWAcc** — the *Device* section must say `AV1 HW decode: yes`. Keep the app open with
   the screen on (iOS pauses background apps).
3. `yt4k --check` → should print `✓ all good`.
4. `yt4k --log` prints the app's status and log (useful when something fails).
5. `yt4k --selftest` → sends a 10 s 4K60 AV1 clip through the phone; it must report
   `600/600 frames` and **≥ 60 fps**.

## Usage

```sh
yt4k "https://www.youtube.com/watch?v=…"          # play from the start
yt4k "https://www.youtube.com/watch?v=…" 12:30    # start at 12:30 (no seeking inside mpv)
yt4k URL --hdr                                    # prefer HDR formats
yt4k URL --bitrate 60                             # HEVC bitrate in Mbps (default 45)
yt4k URL --max-height 1440                        # cap resolution
```

Videos that only exist as HDR in AV1 are played as HDR10 (HEVC Main10); mpv tone-maps them.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `phone closed the connection` | HWAcc went to the background or the cable moved. Reopen the app, run again. |
| `This video has no AV1 format` | Play it with plain mpv (H.264). |
| `yt-dlp failed: Sign in to confirm…` | Sign in to YouTube in your browser and set `--cookies-from-browser` in `~/.config/yt4k/yt-dlp.conf`. |
| Selftest below 60 fps | Phone too warm: take it out of its case, check *Thermal* in the app, try `--bitrate 35`. |
| mpv drops frames | Add `--profile=fast` to mpv (edit `mpv_cmd` in `pc/yt4klib/commands.py`). |
| App won't open after a week | Re-sign it in SideStore/AltStore. |

## Development

Everything builds and tests in GitHub Actions (`.github/workflows/ci.yml`): `swift test` for
HWCore on Linux, `unittest` for yt4k (including an end-to-end run through `pc/fake_phone.py`,
an ffmpeg-based stand-in for the iPhone), and an unsigned iOS build. Pushing a `v*` tag builds
the release (IPA + selftest clip).
