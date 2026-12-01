import Foundation

public struct AV1SequenceHeader: Equatable, Sendable {
    public let profile: UInt8
    public let level: UInt8
    public let tier: UInt8
    public let bitDepth: Int
    public let monochrome: Bool
    public let subsamplingX: Bool
    public let subsamplingY: Bool
    public let chromaSamplePosition: UInt8
    public let colorPrimaries: UInt8
    public let transferCharacteristics: UInt8
    public let matrixCoefficients: UInt8
    public let fullRange: Bool
    public let maxWidth: Int
    public let maxHeight: Int
    /// The complete sequence-header OBU, header bytes included.
    public let obu: Data
}

public enum AV1Error: Error, Equatable {
    case truncated
    case unsupported(String)
}

public enum AV1 {
    static let obuSequenceHeader: UInt8 = 1

    /// Walks the OBUs of one temporal unit and parses the first sequence header, if any.
    public static func findSequenceHeader(in temporalUnit: Data) throws -> AV1SequenceHeader? {
        let bytes = [UInt8](temporalUnit)
        var pos = 0
        while pos < bytes.count {
            let start = pos
            let header = bytes[pos]
            let type = (header >> 3) & 0x0F
            let hasExtension = header & 0x04 != 0
            let hasSize = header & 0x02 != 0
            pos += 1
            if hasExtension {
                guard pos < bytes.count else { throw AV1Error.truncated }
                pos += 1
            }
            let payloadSize: Int
            if hasSize {
                payloadSize = try leb128(bytes, &pos)
            } else {
                payloadSize = bytes.count - pos
            }
            guard payloadSize <= bytes.count - pos else { throw AV1Error.truncated }
            let payloadEnd = pos + payloadSize
            if type == obuSequenceHeader {
                return try parseSequenceHeader(
                    payload: Array(bytes[pos ..< payloadEnd]),
                    obu: Data(bytes[start ..< payloadEnd])
                )
            }
            pos = payloadEnd
        }
        return nil
    }

    /// AV1CodecConfigurationRecord (av1C box payload) per the AV1-ISOBMFF binding §2.3.
    public static func av1C(for seq: AV1SequenceHeader) -> Data {
        let highBitdepth: UInt8 = seq.bitDepth > 8 ? 1 : 0
        let twelveBit: UInt8 = seq.bitDepth == 12 ? 1 : 0
        var out = Data([
            0x81, // marker(1) + version(7) = 1
            seq.profile << 5 | seq.level,
            seq.tier << 7 | highBitdepth << 6 | twelveBit << 5
                | (seq.monochrome ? 1 : 0) << 4
                | (seq.subsamplingX ? 1 : 0) << 3
                | (seq.subsamplingY ? 1 : 0) << 2
                | seq.chromaSamplePosition & 0x03,
            0x00, // no initial_presentation_delay
        ])
        out.append(seq.obu)
        return out
    }

    private static func leb128(_ bytes: [UInt8], _ pos: inout Int) throws -> Int {
        var value = 0
        for i in 0 ..< 8 {
            guard pos < bytes.count else { throw AV1Error.truncated }
            let b = bytes[pos]
            pos += 1
            value |= Int(b & 0x7F) << (i * 7)
            if b & 0x80 == 0 { return value }
        }
        throw AV1Error.unsupported("leb128 longer than 8 bytes")
    }

    // AV1 spec §5.5.1 sequence_header_obu() up to and including color_config().
    private static func parseSequenceHeader(payload: [UInt8], obu: Data) throws -> AV1SequenceHeader {
        var r = BitReader(payload)
        let profile = UInt8(try r.f(3))
        guard profile <= 2 else { throw AV1Error.unsupported("seq_profile \(profile)") }
        _ = try r.flag() // still_picture
        let reducedStillPictureHeader = try r.flag()

        var level: UInt8 = 0
        var tier: UInt8 = 0
        if reducedStillPictureHeader {
            level = UInt8(try r.f(5))
        } else {
            var decoderModelInfoPresent = false
            var bufferDelayLength = 0
            if try r.flag() { // timing_info_present_flag
                _ = try r.f(32) // num_units_in_display_tick
                _ = try r.f(32) // time_scale
                if try r.flag() { _ = try r.uvlc() } // equal_picture_interval
                decoderModelInfoPresent = try r.flag()
                if decoderModelInfoPresent {
                    bufferDelayLength = Int(try r.f(5)) + 1
                    _ = try r.f(32) // num_units_in_decoding_tick
                    _ = try r.f(5) // buffer_removal_time_length_minus_1
                    _ = try r.f(5) // frame_presentation_time_length_minus_1
                }
            }
            let initialDisplayDelayPresent = try r.flag()
            let operatingPoints = Int(try r.f(5)) + 1
            for i in 0 ..< operatingPoints {
                _ = try r.f(12) // operating_point_idc
                let seqLevel = UInt8(try r.f(5))
                let seqTier: UInt8 = seqLevel > 7 ? UInt8(try r.f(1)) : 0
                if i == 0 {
                    level = seqLevel
                    tier = seqTier
                }
                if decoderModelInfoPresent, try r.flag() {
                    _ = try r.f(bufferDelayLength) // decoder_buffer_delay
                    _ = try r.f(bufferDelayLength) // encoder_buffer_delay
                    _ = try r.f(1) // low_delay_mode_flag
                }
                if initialDisplayDelayPresent, try r.flag() {
                    _ = try r.f(4)
                }
            }
        }

        let widthBits = Int(try r.f(4)) + 1
        let heightBits = Int(try r.f(4)) + 1
        let maxWidth = Int(try r.f(widthBits)) + 1
        let maxHeight = Int(try r.f(heightBits)) + 1
        if !reducedStillPictureHeader, try r.flag() { // frame_id_numbers_present_flag
            _ = try r.f(4)
            _ = try r.f(3)
        }
        _ = try r.f(3) // use_128x128_superblock, enable_filter_intra, enable_intra_edge_filter
        if !reducedStillPictureHeader {
            _ = try r.f(4) // interintra_compound, masked_compound, warped_motion, dual_filter
            let enableOrderHint = try r.flag()
            if enableOrderHint { _ = try r.f(2) } // jnt_comp, ref_frame_mvs
            let forceScreenContentTools: UInt32
            if try r.flag() { // seq_choose_screen_content_tools
                forceScreenContentTools = 2 // SELECT_SCREEN_CONTENT_TOOLS
            } else {
                forceScreenContentTools = try r.f(1)
            }
            if forceScreenContentTools > 0 {
                if !(try r.flag()) { _ = try r.f(1) } // seq_choose_integer_mv / seq_force_integer_mv
            }
            if enableOrderHint { _ = try r.f(3) }
        }
        _ = try r.f(3) // enable_superres, enable_cdef, enable_restoration

        // color_config()
        let highBitdepth = try r.flag()
        var bitDepth = 8
        if profile == 2, highBitdepth {
            bitDepth = try r.flag() ? 12 : 10
        } else if highBitdepth {
            bitDepth = 10
        }
        let monochrome = try profile == 1 ? false : r.flag()
        var cp: UInt8 = 2, tc: UInt8 = 2, mc: UInt8 = 2
        if try r.flag() { // color_description_present_flag
            cp = UInt8(try r.f(8))
            tc = UInt8(try r.f(8))
            mc = UInt8(try r.f(8))
        }
        var fullRange: Bool
        var ssx = true, ssy = true
        var csp: UInt8 = 0
        if monochrome {
            fullRange = try r.flag()
        } else if cp == 1, tc == 13, mc == 0 { // sRGB
            fullRange = true
            ssx = false
            ssy = false
        } else {
            fullRange = try r.flag()
            switch profile {
            case 0: (ssx, ssy) = (true, true)
            case 1: (ssx, ssy) = (false, false)
            default:
                if bitDepth == 12 {
                    ssx = try r.flag()
                    ssy = try ssx ? r.flag() : false
                } else {
                    (ssx, ssy) = (true, false)
                }
            }
            if ssx, ssy { csp = UInt8(try r.f(2)) }
        }

        return AV1SequenceHeader(
            profile: profile, level: level, tier: tier, bitDepth: bitDepth, monochrome: monochrome,
            subsamplingX: ssx, subsamplingY: ssy, chromaSamplePosition: csp,
            colorPrimaries: cp, transferCharacteristics: tc, matrixCoefficients: mc, fullRange: fullRange,
            maxWidth: maxWidth, maxHeight: maxHeight, obu: obu
        )
    }
}
