import CoreMedia
import CoreVideo
import Foundation
import HWCore
import QuartzCore
import VideoToolbox

enum TranscoderError: Error, CustomStringConvertible {
    case formatDescription(OSStatus)
    case decoderCreate(OSStatus)
    case encoderCreate(OSStatus)
    case blockBuffer(OSStatus)
    case sampleBuffer(OSStatus)
    case decode(OSStatus)
    case aborted

    var description: String {
        switch self {
        case .formatDescription(let s): return "AV1 format description failed (\(s))"
        case .decoderCreate(let s): return "AV1 hardware decoder unavailable (\(s))"
        case .encoderCreate(let s): return "HEVC encoder create failed (\(s))"
        case .blockBuffer(let s): return "block buffer failed (\(s))"
        case .sampleBuffer(let s): return "sample buffer failed (\(s))"
        case .decode(let s): return "decode submit failed (\(s))"
        case .aborted: return "session aborted"
        }
    }
}

/// AV1 (VideoToolbox HW decode) → HEVC (VideoToolbox HW encode).
/// The decoder's CVPixelBuffer is handed to the encoder as-is: no CPU copy, no conversion.
final class Transcoder {
    typealias Output = (Data, _ completion: @escaping () -> Void) -> Void

    private static let maxInFlight = 8

    private let config: SessionConfig
    private let stats: Stats
    private let output: Output
    private let formatDescription: CMVideoFormatDescription
    private let decoder: VTDecompressionSession
    private let timescale: CMTimeScale
    private let ptsTicks: Int64
    private let frameDuration: CMTime
    private let fps: Double

    private let inFlight = DispatchSemaphore(value: maxInFlight)
    /// All VTCompressionSessionEncodeFrame calls happen here — never inside a VT output handler,
    /// where re-entering VideoToolbox can deadlock it.
    private let encodeQueue = DispatchQueue(label: "hwacc.encode")
    private let lock = NSLock()
    private var encoder: VTCompressionSession?
    private var submitTimes: [Int64: CFTimeInterval] = [:]
    private var aborted = false
    private var invalidated = false
    private var lastGood: CVPixelBuffer?

    init(header: IVFHeader, sequence: AV1SequenceHeader, config: SessionConfig, stats: Stats,
         output: @escaping Output) throws {
        self.config = config
        self.stats = stats
        self.output = output

        // IVF pts are in the stream time base (num/den seconds per tick). That is NOT the frame
        // rate for stream-copied mp4 input (e.g. 1/15360), so the frame rate comes from the PC.
        timescale = CMTimeScale(header.timebaseDen)
        ptsTicks = Int64(max(header.timebaseNum, 1))
        if let num = config.fpsNum, let den = config.fpsDen, num > 0, den > 0 {
            fps = Double(num) / Double(den)
            frameDuration = CMTime(value: CMTimeValue(den), timescale: CMTimeScale(num))
        } else {
            fps = 0 // unknown: no ExpectedFrameRate hint
            frameDuration = .invalid
        }

        var extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: ["av1C": AV1.av1C(for: sequence) as CFData],
            kCMFormatDescriptionExtension_FullRangeVideo: sequence.fullRange,
            kCMFormatDescriptionExtension_Depth: sequence.bitDepth > 8 ? 30 : 24,
        ]
        if let p = CVColorPrimariesGetStringForIntegerCodePoint(Int32(sequence.colorPrimaries)) {
            extensions[kCMFormatDescriptionExtension_ColorPrimaries] = p.takeUnretainedValue()
        }
        if let t = CVTransferFunctionGetStringForIntegerCodePoint(Int32(sequence.transferCharacteristics)) {
            extensions[kCMFormatDescriptionExtension_TransferFunction] = t.takeUnretainedValue()
        }
        if let m = CVYCbCrMatrixGetStringForIntegerCodePoint(Int32(sequence.matrixCoefficients)) {
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = m.takeUnretainedValue()
        }

        var fd: CMVideoFormatDescription?
        var status = CMVideoFormatDescriptionCreate(
            allocator: nil, codecType: kCMVideoCodecType_AV1,
            width: Int32(header.width), height: Int32(header.height),
            extensions: extensions as CFDictionary, formatDescriptionOut: &fd
        )
        guard status == noErr, let fd else { throw TranscoderError.formatDescription(status) }
        formatDescription = fd

        // Ask for exactly the format the HEVC encoder consumes natively, IOSurface-backed.
        let pixelFormat = sequence.bitDepth > 8
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let destination: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: pixelFormat,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
            kCVPixelBufferWidthKey: header.width,
            kCVPixelBufferHeightKey: header.height,
        ]
        let spec: [CFString: Any] = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true]

        var session: VTDecompressionSession?
        status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: fd, decoderSpecification: spec as CFDictionary,
            imageBufferAttributes: destination as CFDictionary, outputCallback: nil,
            decompressionSessionOut: &session
        )
        guard status == noErr, let session else { throw TranscoderError.decoderCreate(status) }
        decoder = session
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    }

    deinit {
        if !invalidated {
            VTDecompressionSessionInvalidate(decoder)
            if let encoder { VTCompressionSessionInvalidate(encoder) }
        }
    }

    private var isAborted: Bool {
        lock.lock(); defer { lock.unlock() }
        return aborted
    }

    /// Submits one temporal unit. Blocks while `maxInFlight` frames are still in the pipeline
    /// (this is what applies backpressure to the PC).
    func submit(_ frame: IVFFrame) throws {
        // No timeout: a paused mpv legitimately stops the pipeline for as long as it likes.
        while inFlight.wait(timeout: .now() + 1) == .timedOut {
            if isAborted { throw TranscoderError.aborted }
        }
        if isAborted { inFlight.signal(); throw TranscoderError.aborted }
        stats.counters.frameIn()

        let size = frame.data.count
        guard size > 0 else { inFlight.signal(); return }
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: size, flags: 0, blockBufferOut: &block
        )
        guard status == noErr, let block else { inFlight.signal(); throw TranscoderError.blockBuffer(status) }
        status = frame.data.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: size)
        }
        guard status == noErr else { inFlight.signal(); throw TranscoderError.blockBuffer(status) }

        var timing = CMSampleTimingInfo(
            duration: frameDuration,
            presentationTimeStamp: CMTime(value: frame.pts * ptsTicks, timescale: timescale),
            decodeTimeStamp: .invalid
        )
        var sampleSize = size
        var sample: CMSampleBuffer?
        status = CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: formatDescription,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sample
        )
        guard status == noErr, let sample else { inFlight.signal(); throw TranscoderError.sampleBuffer(status) }

        lock.lock(); submitTimes[timing.presentationTimeStamp.value] = CACurrentMediaTime(); lock.unlock()

        status = VTDecompressionSessionDecodeFrame(
            decoder, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil
        ) { [weak self] status, _, imageBuffer, pts, duration in
            self?.decoded(status: status, imageBuffer: imageBuffer, pts: pts, duration: duration)
        }
        if status != noErr {
            inFlight.signal()
            throw TranscoderError.decode(status)
        }
    }

    /// Flushes decoder and encoder; returns after every encoded frame was handed to `output`.
    func finish() {
        VTDecompressionSessionFinishDelayedFrames(decoder)
        VTDecompressionSessionWaitForAsynchronousFrames(decoder)
        drainEncoder()
    }

    /// Waits until every queued encode (and any retry queued by the encoder) has completed.
    private func drainEncoder() {
        for _ in 0 ..< 3 {
            encodeQueue.sync {}
            lock.lock(); let enc = encoder; lock.unlock()
            if let enc { VTCompressionSessionCompleteFrames(enc, untilPresentationTimeStamp: .invalid) }
        }
    }

    /// Thread-safe. Makes submit() throw and output() stop; in-flight VT work drains in shutdown().
    func abort() {
        lock.lock(); aborted = true; lock.unlock()
    }

    /// Waits for all VideoToolbox callbacks, then invalidates both sessions. Call on the session's
    /// work queue before releasing the transcoder, so deinit never runs inside a VT callback.
    func shutdown() {
        lock.lock()
        if invalidated { lock.unlock(); return }
        let enc = encoder
        lock.unlock()
        VTDecompressionSessionWaitForAsynchronousFrames(decoder)
        drainEncoder()
        if let enc { VTCompressionSessionInvalidate(enc) }
        VTDecompressionSessionInvalidate(decoder)
        lock.lock(); invalidated = true; lastGood = nil; lock.unlock()
        // Sends cancelled with the connection may never complete; leave the semaphore at or above
        // its initial value (libdispatch traps when a semaphore is freed below it).
        for _ in 0 ..< Self.maxInFlight { inFlight.signal() }
    }

    // MARK: - Decode → encode

    private func decoded(status: OSStatus, imageBuffer: CVImageBuffer?, pts: CMTime, duration: CMTime) {
        var buffer = imageBuffer
        if status == noErr, let imageBuffer {
            lock.lock(); lastGood = imageBuffer; lock.unlock()
        } else {
            // The PC re-times by frame count: a missing frame would shift A/V sync for good.
            // Repeat the previous picture instead.
            lock.lock(); buffer = lastGood; lock.unlock()
            stats.error("AV1 decode failed (\(status)) at pts \(pts.value)\(buffer != nil ? ", repeated previous frame" : "")")
        }
        guard let buffer else {
            stats.frameDropped()
            drop(pts)
            return
        }
        encodeQueue.async { [self] in encode(buffer, pts: pts, duration: duration, retried: false) }
    }

    private func encode(_ buffer: CVPixelBuffer, pts: CMTime, duration: CMTime, retried: Bool) {
        do {
            let enc = try encoderFor(buffer)
            let s = VTCompressionSessionEncodeFrame(
                enc, imageBuffer: buffer, presentationTimeStamp: pts, duration: duration,
                frameProperties: nil, infoFlagsOut: nil
            ) { [weak self] status, flags, sample in
                guard let self else { return }
                if status == noErr, flags.contains(.frameDropped), !retried, !self.isAborted {
                    self.stats.post("encoder dropped a frame, retrying") // keep frame count exact
                    self.encodeQueue.async { self.encode(buffer, pts: pts, duration: duration, retried: true) }
                    return
                }
                self.encoded(status: status, flags: flags, sample: sample, pts: pts)
            }
            if s != noErr {
                stats.error("HEVC encode submit failed (\(s))")
                stats.frameDropped()
                drop(pts)
            }
        } catch {
            stats.error("\(error)")
            stats.frameDropped()
            drop(pts)
        }
    }

    /// Creates the encoder from the first decoded buffer so size and pixel format match exactly.
    private func encoderFor(_ buffer: CVPixelBuffer) throws -> VTCompressionSession {
        lock.lock()
        defer { lock.unlock() }
        if let encoder { return encoder }

        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let tenBit = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session
        )
        guard status == noErr, let session else { throw TranscoderError.encoderCreate(status) }

        func set(_ key: CFString, _ value: CFTypeRef) {
            let s = VTSessionSetProperty(session, key: key, value: value)
            if s != noErr { stats.post("encoder property \(key) not set (\(s))") }
        }
        // RealTime=false: the PC feeds faster than real time until mpv's cache is full, and a
        // real-time encoder drops frames when that happens. Pacing comes from backpressure instead.
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_ProfileLevel,
            tenBit ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel)
        set(kVTCompressionPropertyKey_AverageBitRate, config.bitrate as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, config.keyint as CFNumber)
        if fps > 0 { set(kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber) }
        // Carry the source color description (incl. HDR PQ/HLG) into the HEVC VUI.
        for (attachment, property) in [
            (kCVImageBufferColorPrimariesKey, kVTCompressionPropertyKey_ColorPrimaries),
            (kCVImageBufferTransferFunctionKey, kVTCompressionPropertyKey_TransferFunction),
            (kCVImageBufferYCbCrMatrixKey, kVTCompressionPropertyKey_YCbCrMatrix),
        ] {
            if let v = CVBufferCopyAttachment(buffer, attachment, nil) { set(property, v) }
        }
        VTCompressionSessionPrepareToEncodeFrames(session)
        encoder = session
        stats.post("encoder: HEVC \(tenBit ? "Main10" : "Main") \(width)x\(height) @ \(String(format: "%.2f", fps)) fps, \(config.bitrate / 1_000_000) Mbps")
        return session
    }

    private func encoded(status: OSStatus, flags: VTEncodeInfoFlags, sample: CMSampleBuffer?, pts: CMTime) {
        guard status == noErr, let sample, !flags.contains(.frameDropped) else {
            if status != noErr { stats.error("HEVC encode failed (\(status))") }
            stats.frameDropped()
            drop(pts)
            return
        }
        do {
            let data = try annexB(sample)
            lock.lock()
            let started = submitTimes.removeValue(forKey: pts.value)
            let isAborted = aborted
            lock.unlock()
            if isAborted { inFlight.signal(); return }
            stats.counters.frameOut(bytes: data.count, latency: started.map { CACurrentMediaTime() - $0 } ?? 0)
            output(data) { [inFlight] in inFlight.signal() }
        } catch {
            stats.error("Annex B conversion failed: \(error)")
            drop(pts)
        }
    }

    private func drop(_ pts: CMTime) {
        lock.lock(); submitTimes.removeValue(forKey: pts.value); lock.unlock()
        inFlight.signal()
    }

    private func annexB(_ sample: CMSampleBuffer) throws -> Data {
        var out = Data()
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let isKeyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        var nalLength: Int32 = 4

        if let fd = CMSampleBufferGetFormatDescription(sample) {
            var count = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                fd, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalLength
            )
            if isKeyframe {
                var sets: [Data] = []
                for i in 0 ..< count {
                    var ptr: UnsafePointer<UInt8>?
                    var len = 0
                    if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                        fd, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &len,
                        parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                    ) == noErr, let ptr {
                        sets.append(Data(bytes: ptr, count: len))
                    }
                }
                AnnexB.appendParameterSets(sets, to: &out)
            }
        }

        guard var block = CMSampleBufferGetDataBuffer(sample) else { return out }
        let total = CMBlockBufferGetDataLength(block)
        if !CMBlockBufferIsRangeContiguous(block, atOffset: 0, length: total) {
            var contiguous: CMBlockBuffer?
            CMBlockBufferCreateContiguous(
                allocator: nil, sourceBuffer: block, blockAllocator: nil, customBlockSource: nil,
                offsetToData: 0, dataLength: total, flags: 0, blockBufferOut: &contiguous
            )
            if let contiguous { block = contiguous }
        }
        var pointer: UnsafeMutablePointer<CChar>?
        var length = 0
        let s = CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length,
                                            dataPointerOut: &pointer)
        guard s == noErr, let pointer else { throw TranscoderError.blockBuffer(s) }
        out.reserveCapacity(out.count + length + 64)
        try AnnexB.appendLengthPrefixed(UnsafeRawBufferPointer(start: pointer, count: length),
                                        nalLengthSize: Int(nalLength), to: &out)
        return out
    }
}
