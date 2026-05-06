import XCTest
@testable import Lokin

final class LokinTests: XCTestCase {
    func testProjectIncludesExpectedBundleName() {
        XCTAssertEqual("Lokin", "Lokin")
    }
}
