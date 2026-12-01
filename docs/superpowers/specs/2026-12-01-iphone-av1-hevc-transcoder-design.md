# iPhone AV1 → HEVC transcoder for 4K60 YouTube in mpv — Design

Date: 2026-12-01
Status: draft, awaiting approval

## Intent

The user's PC (Debian 13, sway, Intel i3-9100F, AMD RX 550, 1920×1080 monitor)
can hardware-decode H.264 and HEVC (Main + Main10) via VAAPI, but not AV1 or VP9.
YouTube only serves 1440p/2160p as VP9/AV1. The user already plays ≤1080p H.264
in mpv with hardware decoding; they want **4K60 YouTube in mpv**, hardware-decoded
on the RX 550.

They own an **iPhone Air (A19 Pro)**, which has hardware AV1 decode and HEVC
encode. The iPhone becomes a real-time AV1 → HEVC transcoder, connected to the PC
by **USB**. The app is written here, built into an unsigned IPA by **GitHub Actions
in a public repo**, and sideloaded by the user.

## Goals

- Play a YouTube URL in mpv at **2160p60**, video decoded by the RX 550 (HEVC, VAAPI).
- iPhone transcodes AV1 → HEVC at ≥ 60 fps sustained, with **zero CPU copies of
  frames** on the iPhone (decoder output buffer is handed directly to the encoder).
- Output resolution = source resolution (full 4K; **no** downscaling on the phone —
  user's decision). mpv scales to the 1080p monitor.
- One command on the PC: `yt4k <URL> [start-time]`.

## Non-goals (v1)

- Seeking inside mpv. To jump, restart with a start time (`yt4k URL 12:30`) — user chose this.
- Wi-Fi transport, App Store distribution, YouTube UI, VP9 sources.
- Running yt-dlp or any YouTube logic on the iPhone.

## Anti-goals

- Frame data copied through the CPU on the iPhone, or a pixel-format conversion between
  decoder and encoder.
- YouTube-specific code inside the app (it must keep working when YouTube changes;
  only the PC-side yt-dlp needs updating).

## Constraints

- PC reaches YouTube through a VPN (`tun0`); the iPhone may not be able to. So the PC
  downloads, the phone only transcodes.
- iOS suspends background apps: app must be in the foreground, screen kept awake.
- Sideloaded with a free Apple ID → re-sign every 7 days (SideStore/AltStore/Sideloadly).
- No Mac available: the Xcode project must be generated in CI (XcodeGen), and the
  hardware codecs can only be tested on the real device.
- iPhone Air USB-C = USB 2.0 (480 Mbps). Expected traffic: ~20–30 Mbps AV1 in + ~40–60 Mbps HEVC out.
- PC-side tools present: python3.13, ffmpeg (with libsvtav1 for test clips), yt-dlp, mpv 0.40.
  Missing: `iproxy` → `sudo apt install libusbmuxd-tools libimobiledevice-utils`.

## Approaches considered

1. **Small Swift app using VideoToolbox directly (chosen).** The PC's ffmpeg demuxes and
   sends only AV1 frames (IVF); the phone decodes with `VTDecompressionSession` and encodes
   the same `CVPixelBuffer` with `VTCompressionSession`, returning HEVC Annex B. The PC adds
   audio and pipes to mpv. Fastest path, full encoder control, small app, ~3 min CI builds.
   Cost: hand-written AV1 sequence-header parsing and framing code.
2. **FFmpeg built for iOS, run in-app.** Familiar commands and broad format support, but the
   ffmpeg CLI must be patched to run in-process (no subprocesses on iOS), first CI build
   20–30 min, bigger IPA, less control over 4K60 tuning. Rejected.
3. (Earlier) a-Shell or Shortcuts on the phone: not real time. Modal cloud GPU: YouTube
   blocks datacenter IPs and costs per hour. Rejected before this design.

## Architecture

```
PC (Debian)                                              iPhone Air (HWAcc app, foreground)
───────────                                              ─────────────────────────────────
yt4k URL [t]
 ├─ yt-dlp: pick AV1 video + best audio, get URLs/headers
 ├─ ffmpeg A: video URL → -c:v copy -f ivf ──┐
 │                                           ▼
 │                           iproxy 5555 ⇄ USB (usbmuxd) ⇄ TCP :5555
 │                                                            ├─ IVF reader
 │                                                            ├─ AV1 seq header → av1C → CMFormatDescription
 │                                                            ├─ VTDecompressionSession (HW required)
 │                                                            │      │ CVPixelBuffer (IOSurface, native fmt)
 │                                                            │      ▼  same buffer, no copy
 │                                                            ├─ VTCompressionSession HEVC (real-time)
 │                                           ┌────────────────┴─ AVCC → Annex B, write to socket
 │                                           ▼
 ├─ ffmpeg B: HEVC Annex B (-r fps) + audio URL → -c copy -f matroska → stdout
 └─ mpv --hwdec=vaapi -  (reads ffmpeg B)
```

### Wire protocol (one TCP connection, full duplex)

- PC → phone: one line of JSON config terminated by `\n`, then a raw IVF stream.
  Config v1: `{"v":1,"bitrate":45000000,"keyint":120}` (all optional; defaults in app).
- Phone → PC: raw HEVC Annex B elementary stream. Parameter sets (VPS/SPS/PPS) are
  prepended to every keyframe so a late reader can start.
- End of input (PC half-closes) → phone flushes decoder and encoder, sends remaining
  output, closes. Errors: phone closes the connection and logs the reason in the app.
- Backpressure: at most N (default 8) frames in flight; if the socket can't be written,
  the phone stops reading input. TCP then slows ffmpeg A and the download naturally.

### iPhone app (`HWAcc`)

- Swift, SwiftUI, deployment target iOS 17 (AV1 VT decode), built with the latest Xcode
  on the GitHub macOS runner. `Network.framework` `NWListener` on TCP 5555; one session
  at a time (a new connection replaces the old one).
- **Decoder**: build `av1C` from the Sequence Header OBU of the first keyframe; create the
  format description with the `av1C` sample-description atom; require hardware
  (`RequireHardwareAcceleratedVideoDecoder`). Destination attributes: IOSurface-backed,
  pixel format chosen to match bit depth (8-bit → `420v`, 10-bit → `x420`), which the
  HEVC encoder accepts natively. Asynchronous decode.
- **Encoder**: HEVC Main (8-bit) or Main10 (10-bit), `RealTime=true`,
  `AllowFrameReordering=false`, `PrioritizeEncodingSpeedOverQuality=true`,
  `ExpectedFrameRate` from IVF header, `AverageBitRate` default 45 Mbps (4K60 — config
  overridable), `MaxKeyFrameInterval` 120. Color attachments (primaries, transfer,
  matrix, incl. HDR PQ/HLG) copied from the decoded buffer so mpv tone-maps correctly.
- **Zero-copy path**: decoder callback passes its `CVPixelBuffer` directly to
  `VTCompressionSessionEncodeFrame`. Incoming frame bytes are wrapped in a `CMBlockBuffer`
  over a reused buffer without copying; outgoing NAL data is converted to Annex B in a
  reused output buffer (one unavoidable copy of the *compressed* bitstream, a few MB/s).
- **Keep alive**: `isIdleTimerDisabled = true` while the app is open.
- **UI (one screen)**: listening/connected state, source resolution + bit depth, input fps,
  output fps, average decode+encode latency, output bitrate, thermal state, frames
  dropped/errors, and a scrolling log. At launch it shows whether hardware AV1 decode
  and HEVC encode are reported as supported (`VTIsHardwareDecodeSupported`).
- **Pure logic in a Swift package `HWCore`** (no UIKit/VT): IVF parser, AV1 OBU /
  sequence-header parser and `av1C` builder, AVCC→Annex B converter, config parsing.
  Unit-tested with `swift test` in CI.

### PC side (`pc/yt4k`, Python 3, stdlib only)

- `yt4k URL [start]` (start as `SS`, `MM:SS`, or `HH:MM:SS`):
  1. `yt-dlp -J -f "bv*[vcodec^=av01][height<=2160]+ba"` → video/audio URLs, HTTP headers, fps.
     Prefer 8-bit SDR; `--hdr` prefers 10-bit HDR formats.
  2. Ensure `iproxy 5555 5555` is running (start it if not); connect to `127.0.0.1:5555`.
  3. ffmpeg A reads the video URL (with headers, `-ss start`), writes IVF to the socket.
  4. Socket output → ffmpeg B stdin (`-f hevc -r <fps>`), audio URL as 2nd input
     (same `-ss`), `-c copy -f matroska -` → mpv stdin.
  5. mpv: `--hwdec=vaapi --cache=yes` + a small 4K→1080p friendly profile
     (`vo=gpu-next`, default scaler; `--profile=fast` if frames drop).
  6. Ctrl-C / mpv exit → tear everything down cleanly.
- `yt4k --selftest`: generate a 10 s 3840×2160p60 AV1 clip locally with libsvtav1 (cached),
  send it through the phone, verify the returned HEVC decodes with `ffprobe` and frame count
  matches; print phone throughput (fps). This is the first thing to run after sideloading.
- `yt4k --check`: verify iproxy, device connected (`idevice_id -l`), app reachable.
- Unit tests (`python3 -m unittest`) for argument/time parsing, format selection, and
  command construction; run in CI on Linux.

### Build & release (GitHub Actions, public repo `FengIsGod/hwacc`)

- `ios.yml` on push/PR: `macos-latest`, select latest Xcode, `swift test` for `HWCore`,
  `xcodegen generate`, `xcodebuild -sdk iphoneos -configuration Release
  CODE_SIGNING_ALLOWED=NO`, package `Payload/HWAcc.app` → `HWAcc.ipa`, upload artifact.
  On tag `v*`: attach IPA to a GitHub Release.
- `pc.yml`: Python unit tests on `ubuntu-latest`.

## Success criteria

1. `yt4k --selftest` reports ≥ 60 fps sustained for the 4K60 test clip, output decodes cleanly.
2. A real YouTube 2160p60 AV1 video plays in mpv for 10 minutes with `hwdec=vaapi` active
   (hevc) and no continuous frame drops; phone thermal state not reaching "critical".
3. `yt4k URL 12:30` starts playback at 12:30.

## Risks (verify early)

- **AV1 hardware decode through VideoToolbox on iOS** — the first build shows the
  support flags on screen; selftest proves it. Fallback if missing: none in v1 (would need
  dav1d software decode — new decision).
- **googlevideo throttling** when ffmpeg reads the URL directly; selftest doesn't catch it.
  Fallback: let yt-dlp download to a pipe (`-o -`) and use `--download-sections` for start time.
- **Sustained thermal throttling** at 4K60; mitigation: lower bitrate, phone off its case,
  not charging to 100% (user's choice).
- **RX 550 at 4K60 HEVC + scaling**: decode is within UVD 6.3 limits; if mpv drops frames,
  use `--profile=fast`.
- **usbmuxd connecting to an app listener**: expected to work like other iproxy uses; if
  binding only to loopback fails, bind to all interfaces.

## Left to the builder

File layout, Swift type names, logging format, exact UI layout, retry/timeouts, CI caching.

## Calls made by Claude (user may override)

- App/repo name `HWAcc` / `FengIsGod/hwacc`, TCP port 5555.
- Default bitrate 45 Mbps HEVC for 4K60; keyframe every 2 s.
- Prefer SDR 8-bit; HDR via `--hdr`.
- XcodeGen for the project file; Python stdlib-only PC script.
- `--selftest` as the first validation step.
