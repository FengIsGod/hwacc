import Foundation
import XCTest
@testable import HWCore

final class SessionConfigTests: XCTestCase {
    private func split(_ s: String, maxLength: Int = 4096) throws -> (SessionConfig, Data)? {
        try ConfigLine.split(Data(s.utf8), maxLength: maxLength)
    }

    func testDefaultsAndRemainder() throws {
        let (cfg, rest) = try XCTUnwrap(split("{\"v\":1}\nXYZ"))
        XCTAssertEqual(cfg, SessionConfig())
        XCTAssertEqual(cfg.bitrate, 45_000_000)
        XCTAssertEqual(cfg.keyint, 120)
        XCTAssertEqual(rest, Data("XYZ".utf8))
    }

    func testOverridesBitrateKeepsKeyint() throws {
        let (cfg, rest) = try XCTUnwrap(split("{\"v\":1,\"bitrate\":30000000}\n"))
        XCTAssertEqual(cfg.bitrate, 30_000_000)
        XCTAssertEqual(cfg.keyint, 120)
        XCTAssertTrue(rest.isEmpty)
    }

    func testNoNewlineNeedsMoreBytes() throws {
        XCTAssertNil(try split("{\"v\":1"))
    }

    func testTooLongWithoutNewlineThrows() {
        XCTAssertThrowsError(try split(String(repeating: "a", count: 5000))) {
            XCTAssertEqual($0 as? ConfigLineError, .tooLong)
        }
    }

    func testUnsupportedVersionThrows() {
        XCTAssertThrowsError(try split("{\"v\":2}\n")) {
            XCTAssertEqual($0 as? ConfigLineError, .unsupportedVersion(2))
        }
    }

    func testBadJSONThrows() {
        XCTAssertThrowsError(try split("nope\n")) {
            XCTAssertEqual($0 as? ConfigLineError, .badJSON)
        }
    }

    func testFrameRateFromPC() throws {
        let (cfg, _) = try XCTUnwrap(split("{\"v\":1,\"fps_num\":60000,\"fps_den\":1001}\n"))
        XCTAssertEqual(cfg.fpsNum, 60000)
        XCTAssertEqual(cfg.fpsDen, 1001)
        XCTAssertNil(SessionConfig().fpsNum)
    }
}
