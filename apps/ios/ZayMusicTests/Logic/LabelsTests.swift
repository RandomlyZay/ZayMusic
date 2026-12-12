import XCTest
@testable import ZayMusic

final class LabelsTests: XCTestCase {
    private func rows(_ ids: [String]) -> [[String: Any]] {
        ids.enumerated().map { ["id": $0.element, "playlistIndex": $0.offset, "playlistId": "first"] }
    }

    func testMixDeduplicatesAndKeepsFirstOccurrenceOrder() {
        let groups = [rows(["z", "a", "a", "c", "e"]), rows(["b", "c", "z", "z"]), rows(["c", "a", "z", "d"])]
        let all = LabelMatch.all.songs(in: groups)
        XCTAssertEqual(all.compactMap { $0["id"] as? String }, ["z", "c"])
        XCTAssertNil(all.first?["playlistIndex"])
        XCTAssertNil(all.first?["playlistId"])
        XCTAssertEqual(LabelMatch.any.songs(in: groups).compactMap { $0["id"] as? String }, ["z", "a", "c", "e", "b", "d"])
    }

    func testEmptyLabelAndMalformedRowsDoNotCreatePhantomMatches() {
        let group = rows(["", "a", "yt:123"]) + [["id": "album", "browseKind": "albums"], [:]]
        XCTAssertTrue(LabelMatch.all.songs(in: [group, []]).isEmpty)
        XCTAssertEqual(LabelMatch.any.songs(in: [group, []]).count, 1)
        XCTAssertTrue(LabelMatch.any.songs(in: []).isEmpty)
    }

    func testTogglingTwiceRestoresMixedMembershipWithoutWrites() {
        var draft = LabelDraft()
        draft.toggle("a", original: .some)
        XCTAssertEqual(draft.mark(for: "a", original: .some), .all)
        draft.toggle("a", original: .some)
        XCTAssertEqual(draft.mark(for: "a", original: .some), .some)
        XCTAssertTrue(draft.isEmpty)
    }

    func testMovesApplyAdditionsFirstAndRetrySkipsSuccessfulChanges() {
        var draft = LabelDraft()
        draft.toggle("old", original: .all)
        draft.toggle("new", original: .none)
        let key = draft.create("Pop")
        XCTAssertEqual(draft.orderedIDs(["old", "new", key]), ["new", key, "old"])
        draft.committed("new")
        draft.materialize(key, as: "pop")
        XCTAssertTrue(draft.newNames.isEmpty)
        XCTAssertEqual(draft.orderedIDs(["old", "new", "pop"]), ["pop", "old"])
        draft.committed("pop")
        draft.toggle("old", original: .all)
        XCTAssertTrue(draft.isEmpty)
    }

    func testUncheckedNewLabelDoesNotCreateAnything() {
        var draft = LabelDraft()
        let key = draft.create("Skip me")
        draft.toggle(key, original: .none)
        XCTAssertTrue(draft.orderedIDs([key]).isEmpty)
    }
}
