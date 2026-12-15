import XCTest
@testable import ZayMusic

final class QueueLogicTests: XCTestCase {
    private func row(_ id: String, lane: String, index: Int, autoplay: Bool = false) -> [String: Any] {
        var row: [String: Any] = ["id": id, "title": id.uppercased(), "queueLane": lane, "queueIndex": index]
        if autoplay { row["autoplay"] = true }
        return row
    }

    /// Three songs users queued, then two the album queued: the usual section shape.
    private var rows: [[String: Any]] {
        [row("p0", lane: "priority", index: 0), row("p1", lane: "priority", index: 1),
         row("p2", lane: "priority", index: 2),
         row("m0", lane: "main", index: 3), row("m1", lane: "main", index: 4)]
    }

    // MARK: - Sections

    func testLanesKeepPlaybackOrderAndPositions() {
        let layout = QueueLayout(rows: rows)
        XCTAssertEqual(layout.priority.map(\.songID), ["p0", "p1", "p2"])
        XCTAssertEqual(layout.main.map(\.songID), ["m0", "m1"])
        XCTAssertEqual(layout.priority.map(\.position), [0, 1, 2])
        XCTAssertEqual(layout.main.map(\.position), [0, 1])
        XCTAssertEqual(layout.main.map(\.queueIndex), [3, 4], "The core's own row index is kept for moveItem")
        XCTAssertEqual(layout.priority.map(\.row), [0, 1, 2], "Entries point back at the page's rows")
        XCTAssertEqual(layout.main.map(\.row), [3, 4])
        XCTAssertEqual(layout.autoplayStart, 2, "No radio songs means an empty Autoplay section")
        XCTAssertTrue(layout.autoplay.isEmpty)
    }

    func testRadioSongsFormTheAutoplayTail() {
        var rows = self.rows
        rows.append(row("r0", lane: "main", index: 5, autoplay: true))
        rows.append(row("r1", lane: "main", index: 6, autoplay: true))
        let layout = QueueLayout(rows: rows)
        XCTAssertEqual(layout.autoplayStart, 2)
        XCTAssertEqual(Array(layout.nextUp).map(\.songID), ["m0", "m1"])
        XCTAssertEqual(Array(layout.autoplay).map(\.songID), ["r0", "r1"])
    }

    func testRadioSongDraggedUpStartsAutoplayEarlier() {
        // A radio song above a queued one really is played next, so the split follows the lane.
        let rows = [row("r0", lane: "main", index: 2, autoplay: true), row("m0", lane: "main", index: 3)]
        let layout = QueueLayout(rows: rows)
        XCTAssertEqual(layout.autoplayStart, 0)
        XCTAssertTrue(layout.nextUp.isEmpty)
        XCTAssertEqual(Array(layout.autoplay).map(\.songID), ["r0", "m0"])
    }

    func testUnknownRowsAreIgnored() {
        let rows = self.rows + [["id": "x"], ["id": "y", "queueLane": "radio", "queueIndex": 9]]
        let layout = QueueLayout(rows: rows)
        XCTAssertEqual(layout.priority.count, 3)
        XCTAssertEqual(layout.main.count, 2)
    }

    func testItemsOrderHeadingsSongsAndControls() {
        let items = QueueLayout(rows: rows).items
        XCTAssertEqual(items.map(\.id), [
            "heading-nowPlaying", "now-playing", "heading-nextInQueue",
            "song-priority-p0-0", "song-priority-p1-0", "song-priority-p2-0",
            "heading-nextFrom",
            "song-main-m0-0", "song-main-m1-0",
            "autoplay-toggle", "autoplay-footer",
        ])
    }

    func testEmptyQueueKeepsItsControls() {
        let items = QueueLayout(rows: []).items
        XCTAssertEqual(items, [.heading(.nowPlaying), .nowPlaying,
                               .heading(.nextFrom), .empty, .autoplayToggle, .autoplayFooter])
    }

    func testArtistQueuesKeepAllSongsAndMoveTargetsWithoutAutoplayControls() {
        let layout = QueueLayout(rows: rows + [row("r0", lane: "main", index: 5, autoplay: true)],
                                 showsAutoplay: false)
        XCTAssertFalse(layout.items.contains(.autoplayToggle))
        XCTAssertFalse(layout.items.contains(.autoplayFooter))
        XCTAssertEqual(layout.items.compactMap { $0.entry?.songID }, ["p0", "p1", "p2", "m0", "m1", "r0"])
        XCTAssertEqual(layout.move(from: layout.items.count - 1, to: 7),
                       QueueMove(fromLane: .main, from: 5, toLane: .main, to: 0))
        XCTAssertEqual(QueueLayout(rows: [], showsAutoplay: false).items.last, .empty)
    }

    func testRepeatedSongsGetStableDistinctIdentities() {
        let rows = [row("a", lane: "main", index: 1), row("b", lane: "main", index: 2),
                    row("a", lane: "main", index: 3)]
        let layout = QueueLayout(rows: rows)
        XCTAssertEqual(layout.main.map(\.occurrence), [0, 0, 1])
        XCTAssertEqual(layout.main.map(\.identity), ["song-main-a-0", "song-main-b-0", "song-main-a-1"])
        XCTAssertEqual(Set(layout.items.map(\.id)).count, layout.items.count, "List identities must be unique")
    }

    // MARK: - Moves

    func testMoveDownInsidePriorityLane() {
        let layout = QueueLayout(rows: rows)
        // p0 (flat 3) dropped just before the "Next from" heading: after it is the last priority song.
        XCTAssertEqual(layout.move(from: 3, to: 6), QueueMove(fromLane: .priority, from: 0, toLane: .priority, to: 2))
        // p0 dropped after p1.
        XCTAssertEqual(layout.move(from: 3, to: 5), QueueMove(fromLane: .priority, from: 0, toLane: .priority, to: 1))
    }

    func testMoveUpInsidePriorityLane() {
        let layout = QueueLayout(rows: rows)
        // p2 (flat 5) dropped above p0.
        XCTAssertEqual(layout.move(from: 5, to: 3), QueueMove(fromLane: .priority, from: 2, toLane: .priority, to: 0))
        // p2 dropped back where it was is not a command.
        XCTAssertNil(layout.move(from: 5, to: 5))
        XCTAssertNil(layout.move(from: 5, to: 6))
    }

    func testDropAboveTheNextFromHeadingEndsThePriorityLane() {
        let layout = QueueLayout(rows: rows)
        // m0 (flat 7) dropped between the last priority song and the heading.
        XCTAssertEqual(layout.move(from: 7, to: 6), QueueMove(fromLane: .main, from: 3, toLane: .priority, to: 3))
        // The same drop one row lower is the top of the main lane instead.
        XCTAssertEqual(layout.move(from: 3, to: 7), QueueMove(fromLane: .priority, from: 0, toLane: .main, to: 0))
    }

    func testMoveBetweenLanes() {
        let layout = QueueLayout(rows: rows)
        // p0 dropped between m0 and m1.
        XCTAssertEqual(layout.move(from: 3, to: 8), QueueMove(fromLane: .priority, from: 0, toLane: .main, to: 1))
        // m1 (flat 8) dropped above p0, at the top of the sheet.
        XCTAssertEqual(layout.move(from: 8, to: 0), QueueMove(fromLane: .main, from: 4, toLane: .priority, to: 0))
        // m0 (flat 7) dropped between p1 and p2.
        XCTAssertEqual(layout.move(from: 7, to: 5), QueueMove(fromLane: .main, from: 3, toLane: .priority, to: 2))
    }

    func testMoveInsideMainLane() {
        let layout = QueueLayout(rows: rows)
        // m0 dropped after m1: the last position of a two-song lane.
        XCTAssertEqual(layout.move(from: 7, to: 9), QueueMove(fromLane: .main, from: 3, toLane: .main, to: 1))
        // m1 dropped above m0.
        XCTAssertEqual(layout.move(from: 8, to: 7), QueueMove(fromLane: .main, from: 4, toLane: .main, to: 0))
        // Dropping at the very end of the list appends to the main lane.
        XCTAssertEqual(layout.move(from: 3, to: layout.items.count),
                       QueueMove(fromLane: .priority, from: 0, toLane: .main, to: 2))
    }

    func testMoveAcrossTheAutoplayHeading() {
        var rows = self.rows
        rows.append(row("r0", lane: "main", index: 5, autoplay: true))
        rows.append(row("r1", lane: "main", index: 6, autoplay: true))
        let layout = QueueLayout(rows: rows)
        // Items: 0 now heading, 1 now playing, 2 next-in-queue, 3-5 priority, 6 next-from,
        // 7-8 main, 9 autoplay toggle, 10-11 radio, 12 footer.
        XCTAssertEqual(layout.items.map(\.id)[9], "autoplay-toggle")

        // m0 dropped right after the Autoplay switch: still the first main position (new last radio
        // song would come later), so the drop is before the first radio song.
        XCTAssertEqual(layout.move(from: 7, to: 10), QueueMove(fromLane: .main, from: 3, toLane: .main, to: 1))
        // r0 (flat 10) dropped above m0.
        XCTAssertEqual(layout.move(from: 10, to: 7), QueueMove(fromLane: .main, from: 5, toLane: .main, to: 0))
        // r1 dropped between m0 and m1.
        XCTAssertEqual(layout.move(from: 11, to: 8), QueueMove(fromLane: .main, from: 6, toLane: .main, to: 1))
        // m1 dropped at the very end, after both radio songs.
        XCTAssertEqual(layout.move(from: 8, to: layout.items.count),
                       QueueMove(fromLane: .main, from: 4, toLane: .main, to: 3))
        // A radio song dropped on the "Next in queue" heading goes to the priority lane.
        XCTAssertEqual(layout.move(from: 10, to: 2), QueueMove(fromLane: .main, from: 5, toLane: .priority, to: 0))
    }

    func testDroppingOnYourOwnRowChangesNothing() {
        let layout = QueueLayout(rows: rows)
        XCTAssertNil(layout.move(from: 3, to: 0), "Above the first row is still the top of the lane")
        XCTAssertNil(layout.move(from: 3, to: 2))
        XCTAssertNil(layout.move(from: 7, to: 7))
    }

    func testOnlySongRowsCanMove() {
        let layout = QueueLayout(rows: rows)
        let itemCount = layout.items.count
        for index in 0..<itemCount where layout.items[index].entry == nil {
            XCTAssertNil(layout.move(from: index, to: 3), "Item \(index) is not a song")
        }
        XCTAssertNil(layout.move(from: -1, to: 3))
        XCTAssertNil(layout.move(from: itemCount, to: 3))
    }

    /// Every drag a List can report must be a position the core accepts: an existing source
    /// row index and a destination inside the lane, after the moved row is taken out.
    func testEveryDropStaysInsideTheCoreBounds() {
        var rows = self.rows
        rows.append(row("r0", lane: "main", index: 5, autoplay: true))
        rows.append(row("r1", lane: "main", index: 6, autoplay: true))
        let layout = QueueLayout(rows: rows)
        let items = layout.items
        for from in items.indices {
            guard let entry = items[from].entry else { continue }
            if entry.lane == .priority {
                XCTAssertEqual(entry.queueIndex, entry.position, "The priority lane's rows are its order")
            }
            for to in 0...items.count {
                guard let move = layout.move(from: from, to: to) else { continue }
                XCTAssertEqual(move.fromLane, entry.lane)
                XCTAssertEqual(move.from, entry.queueIndex)
                let length = move.toLane == .priority ? layout.priority.count : layout.main.count
                let limit = length - (move.fromLane == move.toLane ? 1 : 0)
                XCTAssertGreaterThanOrEqual(move.to, 0)
                XCTAssertLessThanOrEqual(move.to, limit, "from \(from) to \(to) exceeds \(move.toLane)")
            }
        }
    }

    func testMovesFollowTheVisiblePositionForRepeatedSongs() {
        let rows = [row("a", lane: "main", index: 1), row("b", lane: "main", index: 2),
                    row("a", lane: "main", index: 3)]
        let layout = QueueLayout(rows: rows)
        // Flat: 0 now heading, 1 now playing, 2 next-from heading,
        // 3 first a, 4 b, 5 second a, 6 autoplay toggle, 7 footer.
        XCTAssertEqual(layout.items.count, 8)
        XCTAssertEqual(layout.move(from: 5, to: 3), QueueMove(fromLane: .main, from: 3, toLane: .main, to: 0))
        XCTAssertEqual(layout.move(from: 3, to: layout.items.count),
                       QueueMove(fromLane: .main, from: 1, toLane: .main, to: 2))
        XCTAssertEqual(layout.move(from: 4, to: 2), QueueMove(fromLane: .main, from: 2, toLane: .priority, to: 0),
                       "Dropping above Next from starts Next in queue")
    }
}
