import XCTest
@testable import ZayMusic

final class PlaylistMembershipTests: XCTestCase {
    func testNoneSomeAndAllChooseTheExpectedAction() {
        let empty = PlaylistMembership(selectionCount: 3, songCount: 10, contains: 0)
        let partial = PlaylistMembership(selectionCount: 3, songCount: 10, contains: 2)
        let full = PlaylistMembership(selectionCount: 3, songCount: 10, contains: 3)
        XCTAssertEqual(empty.mark, .none)
        XCTAssertEqual(empty.requestedEdit, .add)
        XCTAssertEqual(partial.mark, .some)
        XCTAssertEqual(partial.requestedEdit, .add)
        XCTAssertEqual(full.mark, .all)
        XCTAssertEqual(full.requestedEdit, .remove)
    }

    func testPartialAddProjectsOnlyMissingSongsAndRollsBackOnFailure() {
        var state = PlaylistMembership(selectionCount: 3, songCount: 10, contains: 2)
        XCTAssertEqual(state.request(.add), .add)
        XCTAssertEqual(state.mark, .all)
        XCTAssertEqual(state.songCount, 11)
        XCTAssertNil(state.finish(.failed))
        XCTAssertNil(state.saving)
        XCTAssertEqual(state.mark, .some)
        XCTAssertEqual(state.songCount, 10)
        XCTAssertEqual(state.request(.add), .add)
        XCTAssertNil(state.finish(.added(count: 1, queued: 0)))
        XCTAssertEqual(state.mark, .all)
        XCTAssertEqual(state.songCount, 11)
    }

    func testRemoveProjectsDistinctSongsThenUsesServerOccurrenceCount() {
        var state = PlaylistMembership(selectionCount: 2, songCount: 10, contains: 2)
        XCTAssertEqual(state.request(.remove), .remove)
        XCTAssertEqual(state.mark, .none)
        XCTAssertEqual(state.songCount, 8)
        XCTAssertNil(state.finish(.failed))
        XCTAssertEqual(state.mark, .all)
        XCTAssertEqual(state.songCount, 10)
        XCTAssertEqual(state.request(.remove), .remove)
        XCTAssertNil(state.finish(.removed(count: 4)))
        XCTAssertEqual(state.mark, .none)
        XCTAssertEqual(state.songCount, 6)
    }

    func testSamePlaylistSerializesWhileADifferentPlaylistCanStart() {
        var first = PlaylistMembership(selectionCount: 1, songCount: 8, contains: 0)
        var second = PlaylistMembership(selectionCount: 1, songCount: 4, contains: 1)
        XCTAssertEqual(first.request(.add), .add)
        XCTAssertNil(first.request(.remove))
        XCTAssertEqual(first.saving, .add)
        XCTAssertEqual(first.mark, .none)
        XCTAssertEqual(first.songCount, 8)
        XCTAssertEqual(second.request(.remove), .remove)
        XCTAssertNil(second.finish(.removed(count: 1)))
        XCTAssertEqual(first.finish(.added(count: 1, queued: 0)), .remove)
        XCTAssertNil(first.finish(.removed(count: 1)))
        XCTAssertEqual(first.mark, .none)
        XCTAssertEqual(first.songCount, 8)
        XCTAssertEqual(second.songCount, 3)
    }

    func testRapidTapsCoalesceToLastIntent() {
        var state = PlaylistMembership(selectionCount: 1, songCount: 4, contains: 0)
        XCTAssertEqual(state.request(.add), .add)
        XCTAssertNil(state.request(.remove))
        XCTAssertNil(state.request(.add))
        XCTAssertEqual(state.mark, .all)
        XCTAssertEqual(state.songCount, 5)
        XCTAssertNil(state.finish(.added(count: 1, queued: 0)))
        XCTAssertEqual(state.mark, .all)
        XCTAssertEqual(state.songCount, 5)
    }

    func testLaterExplicitAddCanRunAfterFirstAddFails() {
        var state = PlaylistMembership(selectionCount: 1, songCount: 4, contains: 0)
        XCTAssertEqual(state.request(.add), .add)
        XCTAssertNil(state.request(.remove))
        XCTAssertNil(state.request(.add))
        XCTAssertEqual(state.finish(.failed), .add)
        XCTAssertEqual(state.mark, .all)
        XCTAssertNil(state.finish(.added(count: 1, queued: 0)))
        XCTAssertEqual(state.songCount, 5)
    }

    func testRemoveAlreadySatisfiedAfterFailedAddRequiresNoWrite() {
        var state = PlaylistMembership(selectionCount: 1, songCount: 4, contains: 0)
        XCTAssertEqual(state.request(.add), .add)
        XCTAssertNil(state.request(.remove))
        XCTAssertNil(state.finish(.failed))
        XCTAssertEqual(state.mark, .none)
        XCTAssertEqual(state.songCount, 4)
    }

    func testQueuedPreviewStaysTickedAndLockedThroughPartialArrival() {
        var state = PlaylistMembership(selectionCount: 3, songCount: 8, contains: 0)
        XCTAssertEqual(state.request(.add, needsDownload: true), .add)
        XCTAssertEqual(state.mark, .all)
        XCTAssertTrue(state.blocksEditing(needsDownload: true))
        XCTAssertNil(state.request(.remove, needsDownload: true))
        XCTAssertNil(state.finish(.added(count: 1, queued: 2)))
        XCTAssertTrue(state.awaitingDownload)
        XCTAssertEqual(state.songCount, 11)
        state.refresh(selectionCount: 3, songCount: 10, contains: 2)
        XCTAssertTrue(state.awaitingDownload)
        XCTAssertEqual(state.mark, .all)
        XCTAssertEqual(state.songCount, 11)
        XCTAssertNil(state.request(.remove))
        state.refresh(selectionCount: 3, songCount: 11, contains: 3, download: .arrived)
        XCTAssertFalse(state.awaitingDownload)
        XCTAssertEqual(state.request(.remove), .remove)
    }

    func testSinglePreviewCanBeUncheckedBeforeTheServerAcknowledgesItsAdd() {
        var state = PlaylistMembership(selectionCount: 1, songCount: 8, contains: 0)
        XCTAssertEqual(state.request(.add, needsDownload: true), .add)
        XCTAssertFalse(state.blocksEditing(needsDownload: true))
        XCTAssertEqual(state.songCount, 9)
        XCTAssertNil(state.request(.remove, needsDownload: true))
        XCTAssertEqual(state.mark, .none)
        XCTAssertEqual(state.songCount, 8)
        XCTAssertEqual(state.finish(.added(count: 0, queued: 1)), .remove)
        XCTAssertEqual(state.mark, .none, "A late add receipt must not put the check back")
        XCTAssertNil(state.finish(.removed(count: 1)))
        XCTAssertEqual(state.songCount, 8, "The unconfirmed addition never increased the confirmed count")
        XCTAssertEqual(state.mark, .none)
        XCTAssertFalse(state.awaitingDownload)
    }

    func testReopenedSinglePreviewCanBeUncheckedAndRechecked() {
        var state = PlaylistMembership(selectionCount: 1, songCount: 8, contains: 0, awaitingDownload: true)
        XCTAssertEqual(state.mark, .all)
        XCTAssertEqual(state.request(.remove, needsDownload: true), .remove)
        XCTAssertEqual(state.mark, .none)
        XCTAssertEqual(state.songCount, 8)
        state.cancelUnsent(.remove)
        XCTAssertEqual(state.mark, .all)
        XCTAssertEqual(state.songCount, 9)
        XCTAssertTrue(state.awaitingDownload)
        XCTAssertEqual(state.request(.remove, needsDownload: true), .remove)
        XCTAssertNil(state.finish(.removed(count: 0)))
        XCTAssertEqual(state.mark, .none)
        XCTAssertEqual(state.songCount, 8)
        XCTAssertFalse(state.awaitingDownload)
    }

    func testCancelingARecheckKeepsTheAlreadySentUncheck() {
        var state = PlaylistMembership(selectionCount: 1, songCount: 3, contains: 0, awaitingDownload: true)
        XCTAssertEqual(state.request(.remove, needsDownload: true), .remove)
        XCTAssertNil(state.request(.add, needsDownload: true))
        XCTAssertEqual(state.mark, .all)
        state.cancelUnsent(.add)
        XCTAssertEqual(state.mark, .none)
        XCTAssertEqual(state.saving, .remove)
        XCTAssertNil(state.finish(.removed(count: 1)))
        XCTAssertEqual(state.songCount, 3)
    }

    func testFailedDownloadReturnsToActualPartialMembershipAndAllowsRetry() {
        var state = PlaylistMembership(selectionCount: 3, songCount: 8, contains: 1, awaitingDownload: true)
        state.refresh(selectionCount: 3, songCount: 9, contains: 2, download: .failed)
        XCTAssertEqual(state.mark, .some)
        XCTAssertEqual(state.songCount, 9)
        XCTAssertFalse(state.awaitingDownload)
        XCTAssertEqual(state.request(.add, needsDownload: true), .add)
    }

    func testArrivedPreviewUnlocksEvenIfOtherSelectedSongsWereRemovedElsewhere() {
        var state = PlaylistMembership(selectionCount: 2, songCount: 2, contains: 1, awaitingDownload: true)
        state.refresh(selectionCount: 2, songCount: 2, contains: 1, download: .arrived)
        XCTAssertEqual(state.mark, .some)
        XCTAssertEqual(state.songCount, 2)
        XCTAssertFalse(state.awaitingDownload)
    }

    func testRefreshCannotOverwriteAnActiveEditAndEmptySelectionCannotWrite() {
        var state = PlaylistMembership(selectionCount: 1, songCount: 4, contains: 0)
        XCTAssertEqual(state.request(.add), .add)
        state.refresh(selectionCount: 1, songCount: 10, contains: 0)
        XCTAssertEqual(state.songCount, 5)
        XCTAssertEqual(state.saving, .add)
        var empty = PlaylistMembership(selectionCount: 0, songCount: 4, contains: 0)
        XCTAssertNil(empty.request(.add))
        XCTAssertNil(empty.request(.remove))
        XCTAssertEqual(empty.mark, .none)
    }
}
