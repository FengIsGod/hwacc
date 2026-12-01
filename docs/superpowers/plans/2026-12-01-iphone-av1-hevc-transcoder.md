# iPhone AV1 → HEVC Transcoder Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Play 4K60 YouTube AV1 in mpv on the PC, with an iPhone Air transcoding AV1 → HEVC in hardware over USB.

**Architecture:** A pure-Swift package `HWCore` (IVF parsing, AV1 sequence header → `av1C`, AVCC → Annex B, config line) is unit-tested on Linux and macOS. The iOS app `HWAcc` wraps it with Network.framework (TCP 5555) and VideoToolbox (zero-copy decode → encode). A stdlib-only Python tool `yt4k` on the PC runs yt-dlp, ffmpeg, iproxy and mpv. A fake phone (ffmpeg-based) lets the PC side be tested without the iPhone.

**Tech Stack:** Swift 6 / SwiftUI / VideoToolbox / Network.framework, XcodeGen, GitHub Actions (macos-latest, ubuntu-latest), Python 3.13 stdlib, ffmpeg, yt-dlp, mpv, libusbmuxd-tools (iproxy).

**Spec:** `docs/superpowers/specs/2026-12-01-iphone-av1-hevc-transcoder-design.md`

## Global Constraints

- **Nothing is compiled or tested on the user's PC (user's decision: the PC is slow).** No local Swift toolchain, no local test runs, no local video encoding. The PC only edits files and runs `git`/`gh`. Every "Run" step below means: commit, push, `gh run watch --exit-status`, and read the failing job's log with `gh run view --log-failed`.
- Test fixtures are generated in CI by `scripts/make-fixtures.sh` (ffmpeg + libsvtav1 on the runner) and are not committed.

- iOS deployment target 17.0; bundle id `io.github.fengisgod.hwacc`; app name `HWAcc`.
- TCP port 5555 on the phone; PC uses `iproxy 5555 5555` and connects to `127.0.0.1:5555`.
- Wire protocol: PC→phone = one JSON line `{"v":1,"bitrate":…,"keyint":…}\n` then raw IVF; phone→PC = HEVC Annex B with VPS/SPS/PPS before every keyframe.
- Defaults: bitrate 45_000_000, keyint 120, max in-flight frames 8, max IVF frame size 16 MiB, max config line 4096 bytes.
- No CPU copy or format conversion of decoded frames on the iPhone (decoder `CVPixelBuffer` goes straight to the encoder). 8-bit → `kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange`, 10-bit → `kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange`.
- Output resolution = source resolution (no scaling on the phone).
- Encoder: RealTime=true, AllowFrameReordering=false, PrioritizeEncodingSpeedOverQuality=true, HEVC Main / Main10 by bit depth.
- Hardware decode required (`kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder`).
- PC tool: Python stdlib only. Prefer SDR 8-bit; `--hdr` prefers HDR.
- `HWCore` must not import anything Apple-only (it must build with the Linux Swift toolchain).
- Public GitHub repo `FengIsGod/hwacc`; commits end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Review Focus

1. **IVF bytes split at arbitrary TCP read boundaries** (inside the 32-byte header, inside a 12-byte frame header): parser must give identical output. Test: Task 2 `testByteByByteFeedingMatchesWholeFeed`.
2. **Video has no AV1 format** (older or small videos): `yt4k` must exit with a clear message saying so and suggesting plain mpv/avc1, not a traceback. Test: Task 6 `test_no_av1_raises`.
3. **Phone disconnects mid-stream** (app backgrounded, cable pulled): `yt4k` must stop all child processes and exit non-zero with "phone closed the connection" within 5 s. Test: Task 7 `test_fake_phone_early_close_tears_down`.
4. **iproxy missing or no phone attached**: `--check` and `play` print which piece is missing and the install/plug-in hint. Test: Task 7 `test_check_reports_missing_iproxy`.
5. **Non-60 fps sources (24/25/30/50)**: the raw HEVC must be re-timed with the source rate, or audio drifts. Test: Task 6 `test_muxer_uses_source_fps` with 30 and 59.94 (`60000/1001`).

---

### Task 1: Repo + CI skeleton

**Files:**
- Create: `.gitignore`, `README.md` (short: what it is, setup, `yt4k` usage — filled out in Task 8), `HWCore/Package.swift`, `HWCore/Sources/HWCore/HWCore.swift` (empty namespace `public enum HWCoreVersion { public static let string = "0.1.0" }`), `HWCore/Tests/HWCoreTests/SmokeTests.swift`, `.github/workflows/ci.yml`

- [ ] **Step 2:** Write `SmokeTests.testVersion` asserting `HWCoreVersion.string == "0.1.0"`; `Package.swift` swift-tools 5.9, platforms iOS 17 / macOS 14, library `HWCore`, test target `HWCoreTests` with `resources: [.copy("Fixtures")]`.
- [ ] **Step 4:** `ci.yml` jobs: `swift-linux` (ubuntu-latest, `swift:6.0` container or `swift-actions/setup-swift`; `apt-get install -y ffmpeg`; `scripts/make-fixtures.sh`; `swift test --package-path HWCore`), `python` (ubuntu-latest, `python3 -m unittest discover -s pc/tests` — tolerate missing dir until Task 6 by `if [ -d pc/tests ]`). iOS job comes in Task 5.
- [ ] **Step 5:** `gh repo create FengIsGod/hwacc --public --source . --push`. Verify `gh run watch` shows CI green.
- [ ] **Step 6:** Commit (already pushed in step 5; commit before pushing).

### Task 2: IVF streaming reader

**Files:** Create `HWCore/Sources/HWCore/IVF.swift`, `HWCore/Tests/HWCoreTests/IVFTests.swift`, `scripts/make-fixtures.sh` which writes `HWCore/Tests/HWCoreTests/Fixtures/av1_8bit.ivf` (128×72, 10 frames, 60 fps, libsvtav1 `-pix_fmt yuv420p`) and `av1_10bit.ivf` (same, `yuv420p10le`) and prints their ffprobe stream info into the CI log; `Fixtures/` is git-ignored except a `.gitkeep`.

**Interfaces — Produces:**
```swift
public struct IVFHeader: Equatable { public let fourcc: String; public let width: Int; public let height: Int; public let timebaseDen: UInt32; public let timebaseNum: UInt32; public let frameCount: UInt32 }
public struct IVFFrame: Equatable { public let pts: Int64; public let data: Data }
public enum IVFEvent: Equatable { case header(IVFHeader); case frame(IVFFrame) }
public enum IVFError: Error, Equatable { case badSignature, unsupportedVersion(UInt16), frameTooLarge(Int) }
public final class IVFReader { public init(maxFrameSize: Int = 16 << 20); public func feed(_ bytes: Data) throws -> [IVFEvent] }
```
IVF layout: `DKIF`, u16 version 0, u16 header len 32, fourcc, u16 w, u16 h, u32 timebase den, u32 timebase num, u32 frames, u32 unused; each frame: u32 size, u64 pts, payload. All little-endian.

- [ ] **Step 1: Tests:** `testParsesFixtureHeader` (fourcc `AV01`, 128, 72, frames 10); `testParsesAllFrames` (10 `.frame` events, pts 0…9 strictly increasing, first frame non-empty); `testByteByByteFeedingMatchesWholeFeed` (events identical); `testRejectsBadSignature` (`IVFError.badSignature`); `testRejectsOversizedFrame` (reader with `maxFrameSize: 10` → `.frameTooLarge`).
- [ ] **Step 2:** Run, expect compile failure.
- [ ] **Step 3:** Implement `IVFReader` with an internal pending buffer; consume only complete units; never copy a frame payload more than once.
- [ ] **Step 4:** Push; CI `swift-linux` job passes.
- [ ] **Step 5:** Commit `feat(core): IVF streaming reader`.

### Task 3: AV1 sequence header → av1C

**Files:** Create `HWCore/Sources/HWCore/AV1.swift`, `HWCore/Sources/HWCore/BitReader.swift`, test `HWCore/Tests/HWCoreTests/AV1Tests.swift`.

**Interfaces — Consumes:** `IVFReader` (tests use fixtures). **Produces:**
```swift
public struct AV1SequenceHeader: Equatable {
  public let profile: UInt8; public let level: UInt8; public let tier: UInt8
  public let bitDepth: Int; public let monochrome: Bool
  public let subsamplingX: Bool; public let subsamplingY: Bool; public let chromaSamplePosition: UInt8
  public let colorPrimaries: UInt8; public let transferCharacteristics: UInt8; public let matrixCoefficients: UInt8; public let fullRange: Bool
  public let maxWidth: Int; public let maxHeight: Int
  public let obu: Data   // the complete sequence-header OBU, header bytes included
}
public enum AV1Error: Error, Equatable { case truncated, unsupported(String) }
public enum AV1 {
  public static func findSequenceHeader(in temporalUnit: Data) throws -> AV1SequenceHeader?
  public static func av1C(for seq: AV1SequenceHeader) -> Data
}
```
Parse per AV1 spec §5.3 (OBU header, `obu_has_size_field` leb128, extension byte) and §5.5 (sequence_header_obu through color_config). Unspecified color (`color_description_present_flag = 0`) → 2/2/2. `av1C` = `0x81`, `profile<<5 | level`, `tier<<7 | high_bitdepth<<6 | twelve_bit<<5 | mono<<4 | ssx<<3 | ssy<<2 | csp`, `0x00`, then `obu`.

- [ ] **Step 1: Tests:** `test8bitFixture` (profile 0, bitDepth 8, level/tier asserted against the values the fixture script's ffprobe output prints in CI, subsampling true/true, maxWidth ≥128, maxHeight ≥72, obu first byte `0x0A`); `test10bitFixture` (bitDepth 10); `testAv1CLayout` (byte0 `0x81`, byte1 `== profile<<5|level`, total length `4 + obu.count`, suffix equals `obu`); `testFrameWithoutSequenceHeaderReturnsNil` (2nd frame of fixture → nil, assuming svt only emits it on keyframes — check with fixture and adjust to a hand-built temporal delimiter OBU `12 00` if not); `testTruncatedThrows` (first 5 bytes of the OBU → `.truncated`).
- [ ] **Step 2:** Run, expect failure. **Step 3:** Implement. **Step 4:** Pass.
- [ ] **Step 5:** Commit `feat(core): AV1 sequence header parser and av1C`.

### Task 4: Annex B conversion and session config line

**Files:** Create `HWCore/Sources/HWCore/AnnexB.swift`, `HWCore/Sources/HWCore/SessionConfig.swift`, tests `AnnexBTests.swift`, `SessionConfigTests.swift`.

**Produces:**
```swift
public enum AnnexB {
  public static let startCode: [UInt8] = [0, 0, 0, 1]
  public static func appendLengthPrefixed(_ src: UnsafeRawBufferPointer, nalLengthSize: Int, to out: inout Data) throws
  public static func appendParameterSets(_ sets: [Data], to out: inout Data)
}
public enum AnnexBError: Error, Equatable { case truncated, badLengthSize(Int) }
public struct SessionConfig: Equatable, Decodable { public var v = 1; public var bitrate = 45_000_000; public var keyint = 120; public init() }
public enum ConfigLineError: Error, Equatable { case tooLong, badJSON, unsupportedVersion(Int) }
public enum ConfigLine { public static func split(_ buffer: Data, maxLength: Int = 4096) throws -> (SessionConfig, Data)? }  // nil = need more bytes; Data = bytes after '\n'
```
- [ ] **Step 1: Tests:** two NALs `[0,0,0,2,AA,BB, 0,0,0,1,CC]` → `[0,0,0,1,AA,BB,0,0,0,1,CC]`; length size 2 works; declared length past end → `.truncated`; length size 3 → `.badLengthSize(3)`; parameter sets each get a start code. Config: `{"v":1}\nXYZ` → defaults + `XYZ`; `{"v":1,"bitrate":30000000}\n` → bitrate 30M, keyint 120; no newline → nil; 5000 bytes no newline → `.tooLong`; `{"v":2}\n` → `.unsupportedVersion(2)`; `nope\n` → `.badJSON`.
- [ ] **Step 2–4:** fail → implement (custom `init(from:)` using `decodeIfPresent` for defaults) → pass.
- [ ] **Step 5:** Commit `feat(core): Annex B writer and session config line`.

### Task 5: iOS app — shell, server, transcoder, IPA in CI

**Files:** Create `project.yml`, `App/HWAccApp.swift`, `App/StatusView.swift`, `App/Stats.swift`, `App/Capabilities.swift`, `App/Server.swift`, `App/Session.swift`, `App/Transcoder.swift`, `App/Info.plist` (generated by XcodeGen `info` block); modify `.github/workflows/ci.yml` (add `ios` job), create `.github/workflows/release.yml`.

**Interfaces — Consumes:** everything in Tasks 2–4. **Produces (app-internal):**
```swift
@MainActor final class Stats: ObservableObject { @Published state: String; source: String; inFPS: Double; outFPS: Double; latencyMs: Double; outMbps: Double; thermal: ProcessInfo.ThermalState; errors: Int; log: [String]; func append(_ line: String) }
enum Capabilities { static func report() -> [String] }   // "AV1 HW decode: yes/no", "HEVC HW encode: yes/no", "HEVC Main10 encode: yes/no"
final class Server { init(port: UInt16 = 5555, stats: Stats); func start() }   // NWListener; new connection cancels the previous Session
final class Session { init(connection: NWConnection, stats: Stats) }          // config line → IVFReader → Transcoder; backpressure
final class Transcoder {
  init(header: IVFHeader, sequence: AV1SequenceHeader, config: SessionConfig, stats: Stats, output: @escaping (Data, _ completion: @escaping () -> Void) -> Void) throws
  func submit(_ frame: IVFFrame) throws    // blocks the session queue when 8 frames are in flight
  func finish()                            // flush decoder + encoder, then all output delivered
}
```
Key decisions for `Transcoder` (the rest is the builder's):
- `CMVideoFormatDescriptionCreate(codecType: kCMVideoCodecType_AV1, width, height, extensions: [SampleDescriptionExtensionAtoms: ["av1C": AV1.av1C(for:)], plus color extensions mapped from the sequence header])`.
- Decoder destination attributes: pixel format per Global Constraints, `kCVPixelBufferIOSurfacePropertiesKey: [:]`, width/height = source. Use `VTDecompressionSessionDecodeFrame` with `._EnableAsynchronousDecompression`; output callback → `VTCompressionSessionEncodeFrame(pixelBuffer, pts)` with the same buffer.
- Encoder created after the first decoded buffer so dimensions/format match exactly; set `kVTCompressionPropertyKey_ColorPrimaries/TransferFunction/YCbCrMatrix` from the buffer's attachments. Keyframe = `kCMSampleAttachmentKey_NotSync` absent → prepend VPS/SPS/PPS from `CMVideoFormatDescriptionGetHEVCParameterSetAtIndex`.
- In-flight limiter: `DispatchSemaphore(value: 8)`, waited in `submit`, signaled when the output `completion` (NWConnection send completion) fires.
- `Session`: after `finish()` and final send, `connection.send(content: nil, isComplete: true)`; on any error, log to `Stats`, `errors += 1`, cancel connection.
- App: `UIApplication.shared.isIdleTimerDisabled = true` on appear; `NSLocalNetworkUsageDescription` set; listener binds all interfaces (`NWParameters.tcp`, `requiredLocalEndpoint` unset).
- `project.yml`: one iOS app target `HWAcc`, local package `HWCore`, `CODE_SIGNING_ALLOWED: NO`, `ENABLE_BITCODE: NO`, version from `MARKETING_VERSION: 0.1.0`.
- CI `ios` job (macos-latest): `brew install xcodegen`, `swift test --package-path HWCore`, `xcodegen generate`, `xcodebuild -project HWAcc.xcodeproj -scheme HWAcc -sdk iphoneos -configuration Release -derivedDataPath build CODE_SIGNING_ALLOWED=NO build`, zip `Payload/HWAcc.app` → `HWAcc.ipa`, `actions/upload-artifact` name `HWAcc-ipa`. `release.yml` on tag `v*`: same build, `gh release create $TAG HWAcc.ipa`.

- [ ] **Step 1:** Write the files above. Compile check is CI only (no Xcode locally): push to a branch `app` and run `gh run watch`. Expected: `ios` job green, artifact `HWAcc-ipa` present (`gh run view --json artifacts`... or `gh run download -n HWAcc-ipa` produces `HWAcc.ipa`, `unzip -l` shows `Payload/HWAcc.app/HWAcc`).
- [ ] **Step 2:** Fix compile errors from CI logs until green (each fix its own commit).
- [ ] **Step 3:** Merge to `main` (fast-forward), confirm CI green on `main`.

Device behavior (hardware decode, zero-copy, 60 fps) cannot be tested in CI; it is verified in Task 8 with `yt4k --selftest`.

### Task 6: `yt4k` pure logic (PC)

**Files:** Create `pc/yt4k` (executable entry, `#!/usr/bin/env python3`, adds its dir to `sys.path`, calls `yt4klib.cli.main()`), `pc/yt4klib/__init__.py`, `pc/yt4klib/timeparse.py`, `pc/yt4klib/formats.py`, `pc/yt4klib/commands.py`, tests `pc/tests/test_timeparse.py`, `test_formats.py`, `test_commands.py`, fixture `pc/tests/fixtures/info_sample.json` (trimmed real `yt-dlp -J` output: one video with AV1 2160p60 SDR + HDR, VP9, avc1, opus/m4a audio).

**Produces:**
```python
def parse_start(s: str | None) -> float                         # None→0.0; "90"→90; "1:30"→90; "1:02:03"→3723; bad→ValueError
class NoAV1Error(Exception)
@dataclass(frozen=True) class Selection: video_url: str; video_headers: dict[str,str]; audio_url: str; audio_headers: dict[str,str]; fps: Fraction; width: int; height: int; hdr: bool
def select_formats(info: dict, want_hdr: bool, max_height: int = 2160) -> Selection
def sender_cmd(sel: Selection, start: float) -> list[str]       # ffmpeg: headers, -ss, -i video_url, -map 0:v:0 -c:v copy -f ivf pipe:1
def muxer_cmd(sel: Selection, start: float) -> list[str]        # ffmpeg: -f hevc -framerate <fps> -i pipe:0, -ss, headers, -i audio_url, -map 0:v -map 1:a -c copy -f matroska pipe:1
def mpv_cmd(title: str) -> list[str]                            # mpv --hwdec=vaapi --cache=yes --force-media-title=<title> -
def config_line(bitrate: int = 45_000_000, keyint: int = 120) -> bytes
```
Selection rules: video = `vcodec` starts with `av01`, `height <= max_height`; sort by (height, fps, matching dynamic range: SDR unless `want_hdr`, tbr). If `want_hdr` but no HDR AV1, fall back to SDR. Audio: prefer `acodec == "opus"`, highest `abr`. fps: 59.94-ish values (`abs(fps-59.94)<0.01`) → `Fraction(60000,1001)`, 29.97 → `30000,1001`, 23.976 → `24000,1001`, else `Fraction(round(fps))`. Headers passed to ffmpeg as one `-headers` string with `\r\n`-joined `Key: Value` lines.

- [ ] **Step 1: Tests:** `parse_start` cases above incl. `"1:75"`→ValueError; `test_selects_av1_2160p60_sdr`; `test_hdr_preference`; `test_hdr_falls_back_to_sdr`; `test_no_av1_raises` (info with only vp9/avc1 → `NoAV1Error` whose message contains `"no AV1"`); `test_prefers_opus`; `test_sender_cmd` (contains `-ss`, `"12.5"`, `-c:v copy`, `-f ivf`, `pipe:1`, and `-ss` precedes `-i`); `test_muxer_uses_source_fps` (30 → `"30"`, 59.94 → `"60000/1001"` right after `-framerate`); `test_mpv_cmd_uses_vaapi`; `test_config_line` (`b'{"v": 1, "bitrate": 45000000, "keyint": 120}\n'` parsed equals dict, ends with `\n`).
- [ ] **Step 2–4:** Write tests and implementation; push; CI `python` job passes.
- [ ] **Step 5:** Commit `feat(pc): yt4k format selection and command building`.

### Task 7: `yt4k` runner, `--check`, fake phone

**Files:** Create `pc/yt4klib/runner.py`, `pc/yt4klib/cli.py`, `pc/fake_phone.py`, tests `pc/tests/test_runner.py`.

**Consumes:** Task 6. **Produces:**
```python
def check(which=shutil.which, run=subprocess.run) -> list[str]   # problems; [] = OK. Checks iproxy, idevice_id, ffmpeg, yt-dlp, mpv; idevice_id -l non-empty; TCP connect to 127.0.0.1:5555
def ensure_iproxy(port: int = 5555) -> subprocess.Popen | None   # start `iproxy 5555 5555` if 127.0.0.1:5555 refuses; None if already reachable
def run_pipeline(sender: list[str], muxer: list[str], player: list[str], host: str, port: int, config: bytes, input_path: str | None = None) -> int
def selftest(host, port) -> int                                   # downloads release asset selftest-2160p60.ivf (10 s 3840x2160@60 AV1, made in CI) to ~/.cache/yt4k/ once; output counted by parsing Annex B NAL headers in Python (no local decode); prints fps; expects 600 frames
def main(argv: list[str] | None = None) -> int                    # yt4k URL [START] [--hdr] [--bitrate N] | --check | --selftest [--host H --port P]
```
`run_pipeline`: socket connect; send config; thread A copies sender stdout → socket then `shutdown(SHUT_WR)`; thread B copies socket → muxer stdin, closes it on EOF; muxer stdout → player stdin (direct pipe). Peer close before sender EOF → print `phone closed the connection`, terminate all children, return 2. Player exit → terminate everything, return player code. SIGINT → same teardown.
`fake_phone.py --port P [--close-after N]`: TCP server; reads config line, pipes IVF into `ffmpeg -f ivf -i pipe:0 -c:v libx265 -preset ultrafast -x265-params bframes=0 -f hevc pipe:1` (or `hevc_vaapi` with `--vaapi`), writes output back; `--close-after N` closes after N bytes of input.

- [ ] **Step 1: Tests:** `test_check_reports_missing_iproxy` (fake `which` returning None for iproxy → problem text contains `sudo apt install libusbmuxd-tools`); `test_check_reports_no_device` (fake `run` with empty stdout → contains `connect the iPhone`); `test_pipeline_roundtrip_with_fake_phone` (CI `python` job installs ffmpeg and runs `scripts/make-fixtures.sh` first; start fake phone on a free port, sender = `ffmpeg` reading `HWCore/Tests/HWCoreTests/Fixtures/av1_8bit.ivf` as IVF copy, muxer without audio variant, player = `cat > tmpfile`; ffprobe tmpfile → codec `hevc`, 10 frames); `test_fake_phone_early_close_tears_down` (`--close-after 100` → return 2 within 5 s, no child alive).
  Note: `muxer_cmd` needs an audio-less variant for tests — add `audio: bool = True` parameter to `muxer_cmd` in Task 6's file and a test for it here.
- [ ] **Step 2:** Fail. **Step 3:** Implement. **Step 4:** Pass.
- [ ] **Step 6:** Commit `feat(pc): yt4k runner, check, selftest, fake phone`.

### Task 8: Release v0.1 + on-device verification

**Files:** Modify `README.md` (setup: apt install line, sideload with SideStore/AltStore/Sideloadly, first run `yt4k --check`, `yt4k --selftest`, usage, troubleshooting: 7-day re-sign, keep app foreground, `--profile=fast`), optional `pc/install.sh` (symlink `pc/yt4k` into `~/.local/bin`).

- [ ] **Step 1:** README + install script; `release.yml` also generates `selftest-2160p60.ivf` (`testsrc2` 3840x2160@60, 10 s, libsvtav1 preset 10) and attaches it with the IPA; commit; tag `v0.1.0`; push tag; `gh run watch` on release workflow; `gh release view v0.1.0` lists `HWAcc.ipa` and `selftest-2160p60.ivf`.
- [ ] **Step 2 (user):** install apt packages, sideload IPA, open app, read the capability lines (AV1 HW decode must say yes).
- [ ] **Step 3 (user + Claude):** `yt4k --check` → no problems; `yt4k --selftest` → ≥ 60 fps, 600 frames. If not, debug from app log + selftest output.
- [ ] **Step 4 (user):** success criteria 2 and 3 from the spec with a real 2160p60 video.
