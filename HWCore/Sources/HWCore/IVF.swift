import Foundation

public struct IVFHeader: Equatable, Sendable {
    public let fourcc: String
    public let width: Int
    public let height: Int
    public let timebaseDen: UInt32
    public let timebaseNum: UInt32
    public let frameCount: UInt32
}

public struct IVFFrame: Equatable, Sendable {
    public let pts: Int64
    public let data: Data

    public init(pts: Int64, data: Data) {
        self.pts = pts
        self.data = data
    }
}

public enum IVFEvent: Equatable, Sendable {
    case header(IVFHeader)
    case frame(IVFFrame)
    /// In-band end of stream: a frame header with size 0 and pts -1. The PC sends it instead of a
    /// TCP half-close, which usbmuxd/iproxy cannot carry.
    case end
}

public enum IVFError: Error, Equatable {
    case badSignature
    case unsupportedVersion(UInt16)
    case frameTooLarge(Int)
}

/// Incremental IVF parser: feed it bytes in any chunking, get complete events back.
public final class IVFReader {
    private static let fileHeaderSize = 32
    private static let frameHeaderSize = 12

    private let maxFrameSize: Int
    private var buffer: [UInt8] = []
    private var offset = 0
    private var headerRead = false
    private var ended = false

    public init(maxFrameSize: Int = 16 << 20) {
        self.maxFrameSize = maxFrameSize
    }

    public func feed(_ bytes: Data) throws -> [IVFEvent] {
        if ended { return [] }
        buffer.append(contentsOf: bytes)
        var events: [IVFEvent] = []
        while true {
            if !headerRead {
                guard available >= Self.fileHeaderSize else { break }
                events.append(.header(try parseFileHeader()))
                offset += Self.fileHeaderSize
                headerRead = true
                continue
            }
            guard available >= Self.frameHeaderSize else { break }
            let size = Int(u32(at: offset))
            if size == 0, u64(at: offset + 4) == UInt64.max {
                events.append(.end)
                ended = true
                buffer.removeAll()
                offset = 0
                return events
            }
            if size > maxFrameSize { throw IVFError.frameTooLarge(size) }
            guard available >= Self.frameHeaderSize + size else { break }
            let pts = Int64(bitPattern: u64(at: offset + 4))
            let start = offset + Self.frameHeaderSize
            events.append(.frame(IVFFrame(pts: pts, data: Data(buffer[start ..< start + size]))))
            offset = start + size
        }
        compact()
        return events
    }

    private var available: Int { buffer.count - offset }

    private func parseFileHeader() throws -> IVFHeader {
        let b = offset
        guard buffer[b] == 0x44, buffer[b + 1] == 0x4B, buffer[b + 2] == 0x49, buffer[b + 3] == 0x46 else {
            throw IVFError.badSignature // "DKIF"
        }
        let version = u16(at: b + 4)
        guard version == 0 else { throw IVFError.unsupportedVersion(version) }
        let fourcc = String(decoding: buffer[b + 8 ..< b + 12], as: UTF8.self)
        return IVFHeader(
            fourcc: fourcc,
            width: Int(u16(at: b + 12)),
            height: Int(u16(at: b + 14)),
            timebaseDen: u32(at: b + 16),
            timebaseNum: u32(at: b + 20),
            frameCount: u32(at: b + 24)
        )
    }

    /// Drop consumed bytes once they dominate the buffer, keeping appends amortized O(1).
    private func compact() {
        if offset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            offset = 0
        } else if offset > 1 << 20, offset > buffer.count / 2 {
            buffer.removeSubrange(0 ..< offset)
            offset = 0
        }
    }

    private func u16(at i: Int) -> UInt16 {
        UInt16(buffer[i]) | UInt16(buffer[i + 1]) << 8
    }

    private func u32(at i: Int) -> UInt32 {
        UInt32(buffer[i]) | UInt32(buffer[i + 1]) << 8 | UInt32(buffer[i + 2]) << 16 | UInt32(buffer[i + 3]) << 24
    }

    private func u64(at i: Int) -> UInt64 {
        UInt64(u32(at: i)) | UInt64(u32(at: i + 4)) << 32
    }
}
