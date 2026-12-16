import XCTest
@testable import ZayMusic

final class PlaylistLabelOutboxTests: XCTestCase {
    @discardableResult
    private func enqueue(_ outbox: inout LabelOutbox, _ kind: LabelOutboxOperation.Kind,
                         _ playlist: String, key: [String] = ["s1"]) -> LabelOutboxOperation {
        outbox.enqueue(kind: kind, playlistID: playlist, songIDs: ["s1"], selectionKey: key)
    }

    func testLibraryEditsStoreOnlyIdentityAndKeepPreviewMetadata() {
        let rows = LabelOutbox.members([["id": "saved", "title": "Song", "lyrics": "long text"],
                                        ["id": "yt:music", "title": "Song", "artist": "Singer", "track": 2]])
        XCTAssertEqual(rows.first as? [String: String], ["id": "saved"])
        XCTAssertEqual(rows.last?["title"] as? String, "Song")
        XCTAssertEqual(rows.last?["artist"] as? String, "Singer")
        XCTAssertEqual(rows.last?["track"] as? Int, 2)
    }

    func testQueueKeepsTapOrderAndCoalescesIdenticalPendingEdits() {
        var outbox = LabelOutbox()
        let add = enqueue(&outbox, .add, "a")
        XCTAssertEqual(enqueue(&outbox, .add, "a"), add)
        let remove = enqueue(&outbox, .remove, "a")
        XCTAssertEqual(outbox.operations.map(\.id), [add.id, remove.id])
        XCTAssertEqual(outbox.head, add)
        outbox.dequeue(id: add.id)
        XCTAssertEqual(outbox.head, remove)
        XCTAssertTrue(outbox.operation(id: remove.id) != nil)
    }

    func testRapidAddRemoveAddStaysOrderedForTheRunner() {
        var outbox = LabelOutbox()
        enqueue(&outbox, .add, "p")
        enqueue(&outbox, .remove, "p")
        enqueue(&outbox, .add, "p")
        // The second add remains queued behind the remove: the last tap wins
        // only after the earlier intents have run their course.
        XCTAssertEqual(outbox.pendingEdits(selectionKey: ["s1"]).map(\.kind), [.add, .remove, .add])
        XCTAssertTrue(outbox.pendingEdits(selectionKey: ["other"]).isEmpty)
    }

    func testMaterializeRewritesTemporaryLabelEverywhere() {
        var outbox = LabelOutbox()
        outbox.enqueue(kind: .create, playlistID: "new:1", playlistName: "Pop", selectionKey: ["s1"])
        enqueue(&outbox, .add, "new:1")
        outbox.materialize("new:1", as: "real")
        XCTAssertEqual(outbox.operations.map(\.playlistID), ["real", "real"])
        outbox.cancelPlaylist("real")
        XCTAssertTrue(outbox.isEmpty)
    }

    func testFailureBacksOffAndResetDelaysLetsItRunNow() {
        var outbox = LabelOutbox()
        let op = enqueue(&outbox, .add, "a")
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        outbox.recordFailure(id: op.id, now: now)
        XCTAssertEqual(outbox.head?.attempts, 1)
        XCTAssertEqual(outbox.head?.nextAttemptAt, 1001)
        outbox.recordFailure(id: op.id, now: now)
        XCTAssertEqual(outbox.head?.nextAttemptAt, 1002)
        for _ in 0..<10 { outbox.recordFailure(id: op.id, now: now) }
        XCTAssertEqual(outbox.head?.nextAttemptAt, 1060)
        outbox.resetDelays()
        XCTAssertNil(outbox.head?.nextAttemptAt)
        XCTAssertEqual(LabelOutbox.backoffDelay(attempts: 0), 0)
    }

    func testPendingUncheckSurvivesRelaunchAndDoesNotDelayAnotherLabel() throws {
        let now = Date(timeIntervalSinceReferenceDate: 10)
        var outbox = LabelOutbox()
        let undo = outbox.enqueue(kind: .remove, playlistID: "first", songIDs: ["yt:a"],
                                  songsJSON: "{}", selectionKey: ["yt:a"])
        outbox.recordFailure(id: undo.id, now: now)
        let other = outbox.enqueue(kind: .add, playlistID: "second", songIDs: ["yt:a"], selectionKey: ["yt:a"])
        var restored = try XCTUnwrap(outbox.encoded().flatMap(LabelOutbox.init(encoded:)))
        XCTAssertEqual(restored.next(at: now), other)
        restored.dequeue(id: other.id)
        XCTAssertEqual(restored.next(at: now)?.nextAttemptAt, 11)
        restored.resolveRemoval(id: undo.id, libraryID: "yt:wrong")
        XCTAssertEqual(restored.head?.previewToResolve, "yt:a")
        restored.resolveRemoval(id: undo.id, libraryID: "saved")
        let ready = try XCTUnwrap(restored.next(at: now))
        XCTAssertEqual(ready.songIDs, ["saved"])
        XCTAssertEqual(ready.playlistID, "first")
        XCTAssertTrue(ready.isPreviewUndo)
        XCTAssertNil(ready.previewToResolve)
        XCTAssertNil(ready.nextAttemptAt)
        XCTAssertFalse(restored.cancelPreviewRemoval(playlistID: "first", selectionKey: ["yt:a"]))
        restored.recordFailure(id: ready.id, now: now)
        enqueue(&restored, .add, "third")
        XCTAssertEqual(restored.next(at: now)?.id, ready.id, "Ordinary writes still retry in order")
    }

    func testRecheckCancelsOnlyItsOwnUnresolvedRemovalAndIgnoresALateLookup() {
        var outbox = LabelOutbox()
        let old = outbox.enqueue(kind: .remove, playlistID: "first", songIDs: ["yt:a"], selectionKey: ["yt:a"])
        let other = outbox.enqueue(kind: .remove, playlistID: "second", songIDs: ["yt:a"], selectionKey: ["yt:a"])
        XCTAssertFalse(outbox.cancelPreviewRemoval(playlistID: "first", selectionKey: ["yt:b"]))
        XCTAssertTrue(outbox.cancelPreviewRemoval(playlistID: "first", selectionKey: ["yt:a"]))
        let last = outbox.enqueue(kind: .remove, playlistID: "first", songIDs: ["yt:a"], selectionKey: ["yt:a"])
        outbox.resolveRemoval(id: old.id, libraryID: "saved")
        XCTAssertEqual(outbox.operations, [other, last])
    }

    func testStoreRoundTripsAcrossRestart() {
        var store = LabelEditStore()
        store.outbox.enqueue(kind: .create, playlistID: "new:1", playlistName: "Pop", songsJSON: "[{\"id\":\"s1\"}]", selectionKey: ["s1"])
        store.recordPendingPreviews(selectionKey: ["s1"], playlistID: "p", previewIDs: ["yt:2", "yt:1"])
        store.mergeResolvedPreviews(["yt:1": "lib1"])
        var restored = store.encoded().flatMap(LabelEditStore.init(encoded:))
        XCTAssertEqual(restored, store)
        XCTAssertEqual(restored?.pendingPreviews(selectionKey: ["s1"]), ["p": ["yt:1", "yt:2"]])
        XCTAssertEqual(restored?.resolvedPreviews, ["yt:1": "lib1"])
        restored?.forgetPendingPreviews(selectionKey: ["s1"], playlistID: "p")
        XCTAssertTrue(restored?.pendingPreviews.isEmpty == true)
    }

    func testSyncOnlyRetiresDownloadsFiledInEveryRequestedLabel() {
        var store = LabelEditStore()
        let keys = ["yt:a", "yt:b"]
        for label in ["first", "second"] {
            store.recordPendingPreviews(selectionKey: keys, playlistID: label, previewIDs: Set(keys))
        }
        store.mergeResolvedPreviews(["yt:a": "a", "yt:alias": "other"])
        let saved = SavedSongs(songs: [["id": "a"], ["id": "b"]], videos: ["yt:a": "a", "yt:b": "b"])
        let members: [String: Set<String>] = ["first": ["a", "b"], "second": ["a"]]
        XCTAssertTrue(store.reconcile(saved: saved, members: members))
        XCTAssertEqual(store.pendingPreviews(selectionKey: keys), ["second": Set(keys)])
        XCTAssertEqual(store.resolvedPreviews, ["yt:alias": "other"])
        XCTAssertEqual(store.resolutions(for: keys, saved: saved), ["yt:a": "a", "yt:b": "b"])
        XCTAssertFalse(store.reconcile(saved: saved, members: members))
        XCTAssertTrue(store.reconcile(saved: saved, members: ["second": ["a", "b"]]))
        XCTAssertTrue(store.pendingPreviews.isEmpty)
    }

    func testBulkAndLikeAfterFilingAreAddOnly() {
        XCTAssertTrue(LabelToggleRules.isBulk(collectionPresent: true, songCount: 1))
        XCTAssertTrue(LabelToggleRules.isBulk(collectionPresent: false, songCount: 3))
        XCTAssertFalse(LabelToggleRules.isBulk(collectionPresent: false, songCount: 1))
        XCTAssertFalse(LabelToggleRules.canRemove(isBulk: true, likeAfterFiling: false))
        XCTAssertFalse(LabelToggleRules.canRemove(isBulk: false, likeAfterFiling: true))
        XCTAssertTrue(LabelToggleRules.canRemove(isBulk: false, likeAfterFiling: false))
    }

    func testLastLabelRemovalAsksUnlessAnotherHomeIsProven() {
        // Proven other label or proven saved album: remove without asking.
        XCTAssertFalse(LastLabelRemoval.needsConfirmation(otherLabelsContaining: 1, savedAlbum: false, homesReliable: true, savedAlbumReliable: false))
        XCTAssertFalse(LastLabelRemoval.needsConfirmation(otherLabelsContaining: 0, savedAlbum: true, homesReliable: false, savedAlbumReliable: true))
        // No other home and no saved album: always ask.
        XCTAssertTrue(LastLabelRemoval.needsConfirmation(otherLabelsContaining: 0, savedAlbum: false, homesReliable: true, savedAlbumReliable: true))
        // Unproven answers never skip the ask.
        XCTAssertTrue(LastLabelRemoval.needsConfirmation(otherLabelsContaining: 1, savedAlbum: false, homesReliable: false, savedAlbumReliable: true))
        XCTAssertTrue(LastLabelRemoval.needsConfirmation(otherLabelsContaining: 0, savedAlbum: true, homesReliable: true, savedAlbumReliable: false))
    }
}

final class LabelMembershipReadTests: XCTestCase {
    func testUncheckWaitsForTheTargetLabelAndNeverUsesAnUnrelatedSong() throws {
        let read = try XCTUnwrap(LabelMembershipRead([
            "playlists": [["id": "first", "matchedIds": ["other"]], ["id": "second", "matchedIds": ["local"]]],
            "savedAlbumIds": [String](), "resolvedPreviews": ["yt:a": "local"], "failedPreviews": ["yt:b"]
        ], previous: [:]))
        XCTAssertEqual(read.removal(of: "yt:a", from: "first"), .waiting)
        XCTAssertEqual(read.removal(of: "yt:a", from: "second"), .remove("local"))
        XCTAssertEqual(read.removal(of: "yt:a", from: "gone"), .unnecessary)
        XCTAssertEqual(read.removal(of: "yt:b", from: "first"), .unnecessary)
        XCTAssertEqual(read.removal(of: "yt:c", from: "second"), .waiting)
    }

    func testOnlyPreviewIdentityIsSentAndAJobAloneIsNotArrival() throws {
        let query = LabelMembershipRead.request([
            ["id": "lib", "title": "Library", "album": "album"],
            ["id": "yt:a", "title": "Song", "artist": "Artist", "artwork": "unused"]
        ])
        XCTAssertEqual(query["songIds"] as? [String], ["lib", "yt:a"])
        XCTAssertEqual(query["previews"] as? [String: [String: String]],
                       ["yt:a": ["title": "Song", "artist": "Artist"]])
        let read = try XCTUnwrap(LabelMembershipRead([
            "playlists": [["id": "p", "matchedIds": ["b", "b"]]],
            "savedAlbumIds": ["album"], "resolvedPreviews": ["yt:b": "b"], "failedPreviews": ["yt:c"]
        ], previous: ["yt:a": "a"]))
        let row = read.playlists[0]
        XCTAssertEqual(row["contains"] as? Int, 1)
        XCTAssertEqual(read.savedAlbumIDs, ["album"])
        XCTAssertEqual(read.downloadResult(for: ["yt:a", "yt:b"], in: row), .waiting)
        XCTAssertEqual(read.downloadResult(for: ["yt:b"], in: row), .arrived)
        XCTAssertEqual(read.downloadResult(for: ["yt:c"], in: row), .failed)
        XCTAssertEqual(read.downloadResult(for: ["yt:a", "yt:b"], in: ["matchedIds": ["a", "b"]]), .arrived)
        XCTAssertNil(LabelMembershipRead(["playlists": [["id": "p"]], "savedAlbumIds": []], previous: [:]))
    }
}
