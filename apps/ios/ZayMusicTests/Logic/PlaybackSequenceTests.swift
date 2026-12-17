import XCTest
@testable import ZayMusic

final class PlaybackSequenceTests: XCTestCase {
    private final class Item {}
    private let a = Item(), b = Item(), c = Item()

    private func prepared() -> PlaybackSequence<Item> {
        var queue = PlaybackSequence<Item>()
        queue.append(a, songID: "A")
        queue.append(b, songID: "B")
        queue.append(c, songID: "C")
        return queue
    }

    func testPlayerMovesBeforeEndAndLateEndDoesNotAdvanceAgain() {
        var queue = prepared()
        XCTAssertEqual(queue.completedCount(before: b), 1)
        queue.consumeFirst()
        XCTAssertTrue(queue.active === b)
        queue.ended(a)
        XCTAssertEqual(queue.completedCount(before: b), 0)
        XCTAssertEqual(queue.matchingUpcoming(["C", "D"]), 1)
    }

    func testEarlyEndWaitsForTheNewItemsClock() {
        var queue = prepared()
        queue.ended(a)
        XCTAssertEqual(queue.completedCount(before: a), 0)
        XCTAssertEqual(queue.completedCount(before: b), 1)
        queue.consumeFirst()
        XCTAssertEqual(queue.completedCount(before: b), 0)
    }

    func testSeveralShortItemsCanPassBeforeCallbacksRun() {
        var queue = prepared()
        XCTAssertEqual(queue.completedCount(before: c), 2)
        queue.consumeFirst()
        queue.consumeFirst()
        queue.ended(b)
        XCTAssertEqual(queue.completedCount(before: c), 0)
        XCTAssertEqual(queue.completedCount(before: nil), 0, "An empty player may be recovering from failure")
        queue.ended(c)
        XCTAssertEqual(queue.completedCount(before: nil), 1)
        queue.consumeFirst()
        XCTAssertEqual(queue.completedCount(before: nil), 0)
    }

    func testMissingNativePreloadOnlyCompletesTheKnownSong() {
        var queue = prepared()
        queue.ended(a)
        XCTAssertEqual(queue.completedCount(before: nil), 1)
        queue.consumeFirst()
        XCTAssertEqual(queue.completedCount(before: nil), 0)
        XCTAssertTrue(queue.active === b)
    }

    func testRepeatOneAndReplacedItemsUseIdentity() {
        var queue = PlaybackSequence<Item>()
        queue.append(a, songID: "same")
        queue.append(b, songID: "same")
        XCTAssertEqual(queue.completedCount(before: b), 1)
        queue.consumeFirst()
        _ = queue.discard(from: 0)
        queue.append(c, songID: "same")
        queue.ended(a)
        queue.ended(b)
        XCTAssertEqual(queue.completedCount(before: b), 0)
        XCTAssertEqual(queue.completedCount(before: nil), 0)
    }

    func testQueueChangesKeepOnlyTheMatchingPrefix() {
        var queue = prepared()
        XCTAssertEqual(queue.matchingUpcoming(["B", "C"]), 2)
        XCTAssertEqual(queue.matchingUpcoming(["B"]), 1)
        XCTAssertEqual(queue.matchingUpcoming(["B", "P"]), 1)
        XCTAssertEqual(queue.matchingUpcoming(["P", "B"]), 0)
        let dropped = queue.discard(from: 1)
        XCTAssertEqual(dropped.count, 2)
        XCTAssertTrue(queue.active === a)
        queue.ended(c)
        XCTAssertEqual(queue.completedCount(before: nil), 0)
        queue.ended(a)
        XCTAssertEqual(queue.completedCount(before: a), 0)
        XCTAssertEqual(queue.completedCount(before: nil), 1)
    }
}
