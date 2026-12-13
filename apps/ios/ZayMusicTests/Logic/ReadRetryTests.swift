import XCTest
@testable import ZayMusic

final class ReadRetryTests: XCTestCase {
    func testDelaysShareTheBoundedBackoff() {
        XCTAssertEqual(ReadRetryPolicy.delays, [2, 5, 15, 60])
        XCTAssertEqual(ReadRetryPolicy.maximumAttempts, DownloadRetryPolicy.maximumAttempts)
        XCTAssertEqual(ReadRetryPolicy.delay(afterAttempt: 1), 2)
        XCTAssertEqual(ReadRetryPolicy.delay(afterAttempt: 4), 60)
        XCTAssertNil(ReadRetryPolicy.delay(afterAttempt: 5))
        XCTAssertNil(ReadRetryPolicy.delay(afterAttempt: 0))
        XCTAssertNil(ReadRetryPolicy.delay(afterAttempt: -1))
    }

    func testOnlyTheNewestUncancelledRequestMayRetry() {
        XCTAssertTrue(ReadRetryPolicy.isCurrent(request: 3, generation: 3, cancelled: false))
        XCTAssertFalse(ReadRetryPolicy.isCurrent(request: 3, generation: 4, cancelled: false))
        XCTAssertFalse(ReadRetryPolicy.isCurrent(request: 3, generation: 3, cancelled: true))
        XCTAssertFalse(ReadRetryPolicy.isCurrent(request: 0, generation: 1, cancelled: true))
    }
}
