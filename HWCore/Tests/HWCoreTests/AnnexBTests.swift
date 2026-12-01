import Foundation
import XCTest
@testable import HWCore

final class AnnexBTests: XCTestCase {
    private func convert(_ bytes: [UInt8], lengthSize: Int) throws -> [UInt8] {
        var out = Data()
        try bytes.withUnsafeBytes { try AnnexB.appendLengthPrefixed($0, nalLengthSize: lengthSize, to: &out) }
        return [UInt8](out)
    }

    func testConvertsTwoNALsWith4ByteLengths() throws {
        XCTAssertEqual(try convert([0, 0, 0, 2, 0xAA, 0xBB, 0, 0, 0, 1, 0xCC], lengthSize: 4),
                       [0, 0, 0, 1, 0xAA, 0xBB, 0, 0, 0, 1, 0xCC])
    }

    func testConvertsWith2ByteLengths() throws {
        XCTAssertEqual(try convert([0, 2, 0xAA, 0xBB], lengthSize: 2), [0, 0, 0, 1, 0xAA, 0xBB])
    }

    func testAppendsToExistingOutput() throws {
        var out = Data([9])
        try [UInt8]([0, 0, 0, 1, 0xCC]).withUnsafeBytes { try AnnexB.appendLengthPrefixed($0, nalLengthSize: 4, to: &out) }
        XCTAssertEqual([UInt8](out), [9, 0, 0, 0, 1, 0xCC])
    }

    func testLengthPastEndThrowsTruncated() {
        XCTAssertThrowsError(try convert([0, 0, 0, 5, 0xAA], lengthSize: 4)) {
            XCTAssertEqual($0 as? AnnexBError, .truncated)
        }
    }

    func testBadLengthSizeThrows() {
        XCTAssertThrowsError(try convert([0, 0, 1, 0xAA], lengthSize: 3)) {
            XCTAssertEqual($0 as? AnnexBError, .badLengthSize(3))
        }
    }

    func testParameterSetsGetStartCodes() {
        var out = Data()
        AnnexB.appendParameterSets([Data([0x40, 0x01]), Data([0x42])], to: &out)
        XCTAssertEqual([UInt8](out), [0, 0, 0, 1, 0x40, 0x01, 0, 0, 0, 1, 0x42])
    }
}
