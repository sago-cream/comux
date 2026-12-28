import Foundation
import XCTest
@testable import Comux

final class StoreLeaseTests: XCTestCase {
    func testExclusiveLeaseCanBeReacquiredAfterRelease() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try withExtendedLifetime(StoreLease(root: root)) {
            XCTAssertThrowsError(try StoreLease(root: root)) { error in
                XCTAssertEqual((error as? POSIXError)?.code.rawValue, EWOULDBLOCK)
            }
        }
        _ = try StoreLease(root: root)
    }
}
