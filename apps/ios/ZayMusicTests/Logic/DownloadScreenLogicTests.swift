import XCTest
@testable import ZayMusic

final class DownloadScreenLogicTests: XCTestCase {
    func testStorageCopyAndCapacityBar() {
        let summary = downloadStorageSummary(used: 1_200_000_000, free: 48_000_000_000)
        XCTAssertTrue(summary.hasPrefix(ByteCountFormatter.string(fromByteCount: 1_200_000_000, countStyle: .file)))
        XCTAssertTrue(summary.contains(" used · "))
        XCTAssertTrue(summary.hasSuffix("free on this iPhone"))
        XCTAssertEqual(downloadCapacityFraction(used: 100, free: 300), 0.25, accuracy: 0.0001)
        XCTAssertEqual(downloadCapacityFraction(used: 0, free: 0), 0)
        XCTAssertEqual(downloadCapacityFraction(used: 10, free: 0), 1)
    }
}
