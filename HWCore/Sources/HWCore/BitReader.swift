/// MSB-first bit reader (AV1 spec §4.10 f(n), uvlc()).
struct BitReader {
    private let bytes: [UInt8]
    private var bitPos = 0

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    mutating func bit() throws -> UInt32 {
        guard bitPos < bytes.count * 8 else { throw AV1Error.truncated }
        let b = (bytes[bitPos >> 3] >> (7 - UInt8(bitPos & 7))) & 1
        bitPos += 1
        return UInt32(b)
    }

    mutating func f(_ n: Int) throws -> UInt32 {
        var v: UInt32 = 0
        for _ in 0 ..< n { v = try (v << 1) | bit() }
        return v
    }

    mutating func flag() throws -> Bool {
        try bit() == 1
    }

    mutating func uvlc() throws -> UInt32 {
        var leadingZeros = 0
        while try bit() == 0 {
            leadingZeros += 1
            if leadingZeros >= 32 { return UInt32.max }
        }
        return try f(leadingZeros) + (UInt32(1) << leadingZeros) - 1
    }
}
