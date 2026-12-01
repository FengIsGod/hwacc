import Foundation
import XCTest
@testable import HWCore

final class AV1Tests: XCTestCase {
    private func firstFrame(_ name: String) throws -> Data {
        for case .frame(let f) in try IVFReader().feed(try Fixture.data(name)) { return f.data }
        throw AV1Error.truncated
    }

    private func sequence(_ name: String) throws -> AV1SequenceHeader {
        let seq = try AV1.findSequenceHeader(in: try firstFrame(name))
        return try XCTUnwrap(seq, "keyframe must carry a sequence header")
    }

    // Values from scripts/make-fixtures.sh ffprobe output in CI: profile=Main, level=0, 128x72.
    func test8bitFixture() throws {
        let s = try sequence("av1_8bit.ivf")
        XCTAssertEqual(s.profile, 0)
        XCTAssertEqual(s.level, 0)
        XCTAssertEqual(s.tier, 0)
        XCTAssertEqual(s.bitDepth, 8)
        XCTAssertFalse(s.monochrome)
        XCTAssertTrue(s.subsamplingX)
        XCTAssertTrue(s.subsamplingY)
        XCTAssertGreaterThanOrEqual(s.maxWidth, 128)
        XCTAssertGreaterThanOrEqual(s.maxHeight, 72)
        XCTAssertEqual(s.obu.first, 0x0A)
    }

    func test10bitFixture() throws {
        let s = try sequence("av1_10bit.ivf")
        XCTAssertEqual(s.bitDepth, 10)
        XCTAssertEqual(s.profile, 0)
    }

    func testAv1CLayout() throws {
        let s = try sequence("av1_10bit.ivf")
        let c = [UInt8](AV1.av1C(for: s))
        XCTAssertEqual(c[0], 0x81)
        XCTAssertEqual(c[1], s.profile << 5 | s.level)
        XCTAssertEqual(c[2] & 0x40, 0x40, "high_bitdepth set for 10-bit")
        XCTAssertEqual(c[2] & 0x0C, 0x0C, "subsampling x/y set for 4:2:0")
        XCTAssertEqual(c[3], 0)
        XCTAssertEqual(c.count, 4 + s.obu.count)
        XCTAssertEqual(Data(c[4...]), s.obu)
    }

    func testFrameWithoutSequenceHeaderReturnsNil() throws {
        let temporalDelimiter = Data([0x12, 0x00])
        XCTAssertNil(try AV1.findSequenceHeader(in: temporalDelimiter))
    }

    func testFindsSequenceHeaderAfterTemporalDelimiter() throws {
        let frame = Data([0x12, 0x00]) + (try firstFrame("av1_8bit.ivf"))
        XCTAssertEqual(try AV1.findSequenceHeader(in: frame)?.bitDepth, 8)
    }

    func testTruncatedThrows() throws {
        let s = try sequence("av1_8bit.ivf")
        XCTAssertThrowsError(try AV1.findSequenceHeader(in: Data(s.obu.prefix(5)))) {
            XCTAssertEqual($0 as? AV1Error, .truncated)
        }
    }
}
