import XCTest
@testable import HWCore

final class SmokeTests: XCTestCase {
    func testVersion() {
        XCTAssertEqual(HWCoreVersion.string, "0.1.0")
    }
}
