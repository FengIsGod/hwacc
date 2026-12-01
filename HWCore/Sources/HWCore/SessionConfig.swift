import Foundation

/// Options the PC sends as the first line of a session.
public struct SessionConfig: Equatable, Decodable, Sendable {
    public var v = 1
    public var bitrate = 45_000_000
    public var keyint = 120
    /// Exact source frame rate as a fraction, when the PC knows it (IVF time bases are not frame rates).
    public var fpsNum: Int?
    public var fpsDen: Int?

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decodeIfPresent(Int.self, forKey: .v) ?? v
        bitrate = try c.decodeIfPresent(Int.self, forKey: .bitrate) ?? bitrate
        keyint = try c.decodeIfPresent(Int.self, forKey: .keyint) ?? keyint
        fpsNum = try c.decodeIfPresent(Int.self, forKey: .fpsNum)
        fpsDen = try c.decodeIfPresent(Int.self, forKey: .fpsDen)
    }

    private enum CodingKeys: String, CodingKey {
        case v, bitrate, keyint
        case fpsNum = "fps_num"
        case fpsDen = "fps_den"
    }
}

public enum ConfigLineError: Error, Equatable {
    case tooLong
    case badJSON
    case unsupportedVersion(Int)
}

public enum ConfigLine {
    /// Returns the parsed config and the bytes after the newline, or nil if the line is incomplete.
    public static func split(_ buffer: Data, maxLength: Int = 4096) throws -> (SessionConfig, Data)? {
        guard let nl = buffer.firstIndex(of: UInt8(ascii: "\n")) else {
            if buffer.count > maxLength { throw ConfigLineError.tooLong }
            return nil
        }
        guard nl - buffer.startIndex <= maxLength else { throw ConfigLineError.tooLong }
        let config: SessionConfig
        do {
            config = try JSONDecoder().decode(SessionConfig.self, from: buffer[buffer.startIndex ..< nl])
        } catch {
            throw ConfigLineError.badJSON
        }
        guard config.v == 1 else { throw ConfigLineError.unsupportedVersion(config.v) }
        return (config, Data(buffer[(nl + 1)...]))
    }
}
