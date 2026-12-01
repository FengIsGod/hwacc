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
    case stalled

    var description: String {
        switch self {
        case .formatDescription(let s): return "AV1 format description failed (\(s))"
        case .decoderCreate(let s): return "AV1 hardware decoder unavailable (\(s))"
        case .encoderCreate(let s): return "HEVC encoder create failed (\(s))"
        case .blockBuffer(let s): return "block buffer failed (\(s))"
        case .sampleBuffer(let s): return "sample buffer failed (\(s))"
        case .decode(let s): return "decode submit failed (\(s))"
        case .stalled: return "no output for 5 s (decoder/encoder or PC stalled)"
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
    private let frameTicks: Int64
    private let fps: Double

    private let inFlight = DispatchSemaphore(value: maxInFlight)
    private let lock = NSLock()
    private var encoder: VTCompressionSession?
    private var submitTimes: [Int64: CFTimeInterval] = [:]
    private var aborted = false

    init(header: IVFHeader, sequence: AV1SequenceHeader, config: SessionConfig, stats: Stats,
         output: @escaping Output) throws {
        self.config = config
        self.stats = stats
        self.output = output

        // IVF timebase is num/den seconds per tick.
        timescale = CMTimeScale(header.timebaseDen)
        frameTicks = Int64(max(header.timebaseNum, 1))
        fps = Double(header.timebaseDen) / Double(max(header.timebaseNum, 1))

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
        VTDecompressionSessionInvalidate(decoder)
        if let encoder { VTCompressionSessionInvalidate(encoder) }
    }

    /// Submits one temporal unit. Blocks while `maxInFlight` frames are still in the pipeline
    /// (this is what applies backpressure to the PC).
    func submit(_ frame: IVFFrame) throws {
        guard inFlight.wait(timeout: .now() + 5) == .success else { throw TranscoderError.stalled }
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
            duration: CMTime(value: frameTicks, timescale: timescale),
            presentationTimeStamp: CMTime(value: frame.pts * frameTicks, timescale: timescale),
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
        lock.lock(); let enc = encoder; lock.unlock()
        if let enc { VTCompressionSessionCompleteFrames(enc, untilPresentationTimeStamp: .invalid) }
    }

    func abort() {
        lock.lock(); aborted = true; lock.unlock()
        // Wake a blocked submit() so the session thread can exit.
        for _ in 0 ..< Self.maxInFlight { inFlight.signal() }
    }

    // MARK: - Decode → encode

    private func decoded(status: OSStatus, imageBuffer: CVImageBuffer?, pts: CMTime, duration: CMTime) {
        guard status == noErr, let imageBuffer else {
            stats.error("AV1 decode failed (\(status)) at pts \(pts.value)")
            drop(pts)
            return
        }
        do {
            let enc = try encoderFor(imageBuffer)
            let s = VTCompressionSessionEncodeFrame(
                enc, imageBuffer: imageBuffer, presentationTimeStamp: pts, duration: duration,
                frameProperties: nil, infoFlagsOut: nil
            ) { [weak self] status, flags, sample in
                self?.encoded(status: status, flags: flags, sample: sample, pts: pts)
            }
            if s != noErr {
                stats.error("HEVC encode submit failed (\(s))")
                drop(pts)
            }
        } catch {
            stats.error("\(error)")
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
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_ProfileLevel,
            tenBit ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel)
        set(kVTCompressionPropertyKey_AverageBitRate, config.bitrate as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, config.keyint as CFNumber)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber)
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
