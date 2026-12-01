import Foundation
import XCTest
@testable import HWCore

final class IVFTests: XCTestCase {
    private func frames(_ events: [IVFEvent]) -> [IVFFrame] {
        events.compactMap { if case .frame(let f) = $0 { return f } else { return nil } }
    }

    func testParsesFixtureHeader() throws {
        let events = try IVFReader().feed(try Fixture.data("av1_8bit.ivf"))
        guard case .header(let h)? = events.first else { return XCTFail("first event must be header") }
        XCTAssertEqual(h.fourcc, "AV01")
        XCTAssertEqual(h.width, 128)
        XCTAssertEqual(h.height, 72)
        XCTAssertEqual(h.frameCount, 10)
    }

    func testParsesAllFrames() throws {
        let fs = frames(try IVFReader().feed(try Fixture.data("av1_8bit.ivf")))
        XCTAssertEqual(fs.count, 10)
        XCTAssertEqual(fs.first?.pts, 0)
        XCTAssertFalse(fs[0].data.isEmpty)
        for i in 1..<fs.count { XCTAssertGreaterThan(fs[i].pts, fs[i - 1].pts) }
    }

    func testByteByByteFeedingMatchesWholeFeed() throws {
        let data = try Fixture.data("av1_8bit.ivf")
        let whole = try IVFReader().feed(data)
        let reader = IVFReader()
        var pieces: [IVFEvent] = []
        for b in data { pieces += try reader.feed(Data([b])) }
        XCTAssertEqual(pieces, whole)
        XCTAssertEqual(pieces.count, 11)
    }

    func testRejectsBadSignature() throws {
        var data = try Fixture.data("av1_8bit.ivf")
        data[data.startIndex] = UInt8(ascii: "X")
        XCTAssertThrowsError(try IVFReader().feed(data)) { XCTAssertEqual($0 as? IVFError, .badSignature) }
    }

    func testRejectsOversizedFrame() throws {
        let data = try Fixture.data("av1_8bit.ivf")
        XCTAssertThrowsError(try IVFReader(maxFrameSize: 10).feed(data)) {
            guard case .frameTooLarge? = $0 as? IVFError else { return XCTFail("got \($0)") }
        }
    }
}
