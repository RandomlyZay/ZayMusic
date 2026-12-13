import XCTest
@testable import ZayMusic

final class DownloadRetryTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    func testDelaysAreBoundedAndIncreasing() {
        XCTAssertEqual(DownloadRetryPolicy.delays, [2, 5, 15, 60])
        XCTAssertEqual(DownloadRetryPolicy.maximumAttempts, 5)
        XCTAssertEqual(DownloadRetryPolicy.delay(afterAttempt: 1), 2)
        XCTAssertEqual(DownloadRetryPolicy.delay(afterAttempt: 4), 60)
        XCTAssertNil(DownloadRetryPolicy.delay(afterAttempt: 5))
        XCTAssertNil(DownloadRetryPolicy.delay(afterAttempt: 0))
    }

    func testAttemptStaysBlockedUntilDueThenBecomesEligible() {
        var tracker = DownloadRetryTracker()
        tracker.recordAttempt("a", at: start)
        XCTAssertEqual(tracker.attemptCount(for: "a"), 1)
        XCTAssertTrue(tracker.blocked(at: start).contains("a"))
        XCTAssertTrue(tracker.blocked(at: start.addingTimeInterval(1)).contains("a"))
        XCTAssertFalse(tracker.blocked(at: start.addingTimeInterval(2)).contains("a"))
        XCTAssertEqual(tracker.nextDueDate(after: start), start.addingTimeInterval(2))
        XCTAssertNil(tracker.nextDueDate(after: start.addingTimeInterval(2)))
    }

    func testRetriesExhaustAfterMaximumAttemptsUntilReset() {
        var tracker = DownloadRetryTracker()
        var now = start
        for _ in 0..<DownloadRetryPolicy.maximumAttempts {
            tracker.recordAttempt("a", at: now)
            XCTAssertTrue(tracker.blocked(at: now).contains("a"))
            now = now.addingTimeInterval(3_600)
        }
        XCTAssertTrue(tracker.blocked(at: now).contains("a"))
        XCTAssertEqual(tracker.attemptCount(for: "a"), DownloadRetryPolicy.maximumAttempts)
        XCTAssertTrue(tracker.isExhausted("a"))
        XCTAssertNil(tracker.nextDueDate(after: start))
        tracker.reset()
        XCTAssertTrue(tracker.isEmpty)
        XCTAssertFalse(tracker.blocked(at: now).contains("a"))
    }

    func testObservedFailureWithoutAttemptIsScheduledOnce() {
        var tracker = DownloadRetryTracker()
        tracker.observeFailed(["a"], at: start)
        tracker.observeFailed(["a"], at: start.addingTimeInterval(500))
        XCTAssertEqual(tracker.attemptCount(for: "a"), 1)
        XCTAssertEqual(tracker.nextDueDate(after: start), start.addingTimeInterval(2))
        XCTAssertFalse(tracker.blocked(at: start.addingTimeInterval(3)).contains("a"))
    }

    func testForgetClearsReadyAndRemovedSongs() {
        var tracker = DownloadRetryTracker()
        tracker.recordAttempt("a", at: start)
        tracker.recordAttempt("b", at: start)
        tracker.forget(["a"])
        XCTAssertTrue(tracker.isEmpty == false)
        XCTAssertEqual(tracker.attemptCount(for: "a"), 0)
        XCTAssertEqual(tracker.attemptCount(for: "b"), 1)
        tracker.forget(["b"])
        XCTAssertTrue(tracker.isEmpty)
    }

    func testNextDueIsEarliestFutureRetry() {
        var tracker = DownloadRetryTracker()
        tracker.recordAttempt("late", at: start.addingTimeInterval(10))
        tracker.recordAttempt("early", at: start)
        tracker.recordAttempt("early", at: start) // second attempt waits 5s from the retry
        XCTAssertEqual(tracker.nextDueDate(after: start), start.addingTimeInterval(5))
    }
}
