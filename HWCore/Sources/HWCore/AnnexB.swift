import Foundation

public enum AnnexBError: Error, Equatable {
    case truncated
    case badLengthSize(Int)
}

/// Converts VideoToolbox's length-prefixed (AVCC/HVCC) NAL units to an Annex B byte stream.
public enum AnnexB {
    public static let startCode: [UInt8] = [0, 0, 0, 1]

    public static func appendLengthPrefixed(_ src: UnsafeRawBufferPointer, nalLengthSize: Int, to out: inout Data) throws {
        guard [1, 2, 4].contains(nalLengthSize) else { throw AnnexBError.badLengthSize(nalLengthSize) }
        var pos = 0
        while pos < src.count {
            guard src.count - pos >= nalLengthSize else { throw AnnexBError.truncated }
            var length = 0
            for i in 0 ..< nalLengthSize { length = length << 8 | Int(src[pos + i]) }
            pos += nalLengthSize
            guard length <= src.count - pos else { throw AnnexBError.truncated }
            out.append(contentsOf: startCode)
            out.append(contentsOf: UnsafeRawBufferPointer(rebasing: src[pos ..< pos + length]))
            pos += length
        }
    }

    public static func appendParameterSets(_ sets: [Data], to out: inout Data) {
        for set in sets {
            out.append(contentsOf: startCode)
            out.append(set)
        }
    }
}
