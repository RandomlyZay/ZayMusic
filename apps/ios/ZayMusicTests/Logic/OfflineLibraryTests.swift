import XCTest
@testable import ZayMusic

final class OfflineLibraryTests: XCTestCase {
    private let snapshot: [String: Any] = [
        "songs": [["id": "a"], ["id": "b", "starred": "1"], ["id": "c"]],
        "removed": ["d"], "singleIds": ["a", "b"], "revision": "one"
    ]
    func testFollowStateDistinguishesMissingArtistDataFromAnEmptyList() throws {
        XCTAssertNil(try XCTUnwrap(OfflineLibrary(snapshot)).followedArtistIDs)
        var updated = snapshot
        updated["artists"] = [[String: Any]]()
        XCTAssertEqual(try XCTUnwrap(OfflineLibrary(updated)).followedArtistIDs, [])
        updated["artists"] = [["id": "ytartist:one"], ["id": "local"], ["id": "ytartist:one"]]
        XCTAssertEqual(try XCTUnwrap(OfflineLibrary(updated)).followedArtistIDs, ["ytartist:one", "local"])
    }

    func testBulkSyncLeavesRoomForPlayback() throws {
        let library = try XCTUnwrap(OfflineLibrary(snapshot))
        let first = library.batch(marks: [:], attempted: [], free: 4_000_000_000)
        XCTAssertEqual(first.songs.compactMap { $0["id"] as? String }, ["b", "a"])
        let busy = ["a": DownloadMark(state: "downloading"), "b": DownloadMark(state: "downloading")]
        let next = library.batch(marks: busy, attempted: [], free: 4_000_000_000)
        XCTAssertTrue(next.songs.isEmpty)
    }

    func testPausePreservesCountsAndBlocksRefillsUntilResume() throws {
        let library = try XCTUnwrap(OfflineLibrary(snapshot))
        let marks = ["a": DownloadMark(state: "ready"), "b": DownloadMark(state: "downloading", progress: 0.5)]
        let paused = library.batch(marks: marks, attempted: [], free: 4_000_000_000, paused: true)
        XCTAssertTrue(paused.songs.isEmpty)
        XCTAssertEqual(paused.ready, 1)
        XCTAssertEqual(paused.active, 1)
        XCTAssertEqual(paused.failed, 0)
        let resumed = library.batch(marks: marks, attempted: [], free: 4_000_000_000, paused: false)
        XCTAssertEqual(resumed.songs.compactMap { $0["id"] as? String }, ["c"])
    }

    func testInitialBulkAndSingleSavesShareOneTransferWindow() throws {
        let library = try XCTUnwrap(OfflineLibrary(snapshot))
        let batch = library.batch(marks: [:], attempted: [], free: 4_000_000_000, limit: 3)
        XCTAssertEqual(batch.songs.compactMap { $0["id"] as? String }, ["b", "a", "c"])
        let active = ["c": DownloadMark(state: "downloading")]
        XCTAssertTrue(library.batch(marks: active, attempted: [], free: 4_000_000_000, limit: 1).songs.isEmpty)
    }

    func testLowSpaceAndRetriesDoNotEvictOrLoop() throws {
        let library = try XCTUnwrap(OfflineLibrary(snapshot))
        let marks = ["a": DownloadMark(state: "ready")]
        let small = library.batch(marks: marks, attempted: [], free: 1_300_000_000)
        XCTAssertEqual(small.songs.compactMap { $0["id"] as? String }, ["b"])
        XCTAssertTrue(small.storageLimited)
        XCTAssertEqual(small.ready, 1)
        let retry = library.batch(marks: marks, attempted: ["b"], free: 4_000_000_000)
        XCTAssertEqual(retry.songs.compactMap { $0["id"] as? String }, ["c"])
        XCTAssertEqual(retry.failed, 1)
        XCTAssertTrue(library.batch(marks: [:], attempted: [], free: 850_000_000).songs.isEmpty)
        XCTAssertTrue(library.batch(marks: ["a": DownloadMark(state: "downloading")], attempted: [], free: 4_000_000_000, limit: 1).songs.isEmpty)
    }

    func testMalformedSnapshotNeverRemovesDownloads() {
        for bad in [["removed": ["a"]], ["songs": [["id": "a"], ["id": "a"]]], ["revision": ""], ["removed": false]] as [[String: Any]] {
            XCTAssertNil(OfflineLibrary(snapshot.merging(bad) { _, new in new }))
        }
        XCTAssertNil(OfflineLibrary([:]))
        XCTAssertEqual(OfflineLibrary(snapshot)?.removed, ["d"])
    }
}

extension OfflineLibraryTests {
    func testCheckmarkFollowsMembershipThroughRemovalAndUndo() throws {
        let library = try XCTUnwrap(OfflineLibrary(snapshot))
        var saved = library.savedSongs
        let liked = ["id": "b", "starred": "1"]
        XCTAssertNotNil(saved.match(["id": "a"]))
        XCTAssertNotNil(saved.match(liked))
        XCTAssertNil(saved.match(["id": "d", "starred": "1"]))
        XCTAssertNil(saved.match(["id": "a", "browseKind": "albums"]))
        saved.remove(["b"])
        XCTAssertNil(saved.match(liked))
        saved.restore(["b"])
        XCTAssertNotNil(saved.match(liked))
        let offline = SavedSongs(removed: ["b"])
        XCTAssertNil(offline.match(liked))
        XCTAssertNotNil(offline.match(["id": "a"]))
    }

    func testSavedPreviewUsesOnlyUnambiguousLibraryRecording() {
        let preview: [String: Any] = ["id": "yt:preview", "title": "LOVE", "artist": "Musiq Soulchild", "duration": 305]
        var track = preview
        track["id"] = "local"
        track["title"] = "Love"
        track["duration"] = 304
        var saved = SavedSongs(songs: [track])
        XCTAssertEqual(saved.match(preview)?["id"] as? String, "local")
        XCTAssertNil(saved.match(preview.merging(["duration": 390]) { _, new in new }))
        XCTAssertNil(saved.match(["id": "yt:new", "starred": "1"]))
        saved.remove(["local"])
        XCTAssertNil(saved.match(preview))
        var another = track
        another["id"] = "other"
        XCTAssertNil(SavedSongs(songs: [track, another]).match(preview))
    }
}

extension OfflineLibraryTests {
    func testOldAACUpgradesAfterMissingSongsAndLeavesNativeM4AAlone() throws {
        let response: [String: Any] = [
            "songs": [["id": "old", "suffix": "opus"], ["id": "native", "suffix": "m4a"],
                      ["id": "new", "suffix": "opus"]],
            "revision": "v2", "removed": [String](), "singleIds": ["old", "new"]
        ]
        let library = try XCTUnwrap(OfflineLibrary(response))
        let marks = downloadMarks(["old": ["state": "ready", "m4a": true],
                                   "native": ["state": "ready", "m4a": true]])
        let batch = library.batch(marks: marks, attempted: [], free: 5_000_000_000)
        XCTAssertEqual(batch.songs.compactMap { $0["id"] as? String }, ["new", "old"])
        XCTAssertEqual(batch.ready, 2)
        let done = library.batch(marks: ["old": DownloadMark(state: "ready")],
                                 attempted: [], free: 5_000_000_000)
        XCTAssertFalse(done.songs.contains { $0["id"] as? String == "old" })
    }

    func testPhoneAudioKeepsOpusUnlessTheSystemNeedsAppleLossless() throws {
        let url = try XCTUnwrap(URL(string: "https://example.invalid/api/fetch/audio/song/original.mp4"))
        XCTAssertEqual(phoneAudioURL(url, supportsOpus: true), url)
        XCTAssertEqual(phoneAudioURL(url, supportsOpus: false).query, "alac=true")
        let preview = try XCTUnwrap(URL(string: "https://example.invalid/api/fetch/preview/song"))
        XCTAssertEqual(phoneAudioURL(preview, supportsOpus: false), preview)
        let local = URL(fileURLWithPath: "/audio/track.mp4")
        XCTAssertEqual(phoneAudioURL(local, supportsOpus: false), local)
    }
}

extension OfflineLibraryTests {
    func testOfflineCleanupOnlyRetiresExplicitStreamOnlyAndRemovedIDs() throws {
        var data = snapshot
        data["listenLater"] = ["streamOnlyIds": ["a", "c"], "items": [["id": "a"]], "videos": [:]]
        let marks = ["a": DownloadMark(state: "ready"), "b": DownloadMark(state: "ready"),
                     "c": DownloadMark(state: "downloading"), "d": DownloadMark(state: "ready"),
                     "unknown": DownloadMark(state: "ready")]
        let library = try XCTUnwrap(OfflineLibrary(data))
        let obsolete = library.obsoleteDownloads(in: marks)
        XCTAssertEqual(obsolete, ["a", "c", "d"])
        XCTAssertEqual(library.listenLater.songs.first?["id"] as? String, "a")
        XCTAssertTrue(library.obsoleteDownloads(in: marks.filter { !obsolete.contains($0.key) }).isEmpty)
        // Saving a song to another label protects its copy on the next sync.
        data["listenLater"] = ["streamOnlyIds": ["c"], "items": [], "videos": [:]]
        XCTAssertEqual(OfflineLibrary(data)?.obsoleteDownloads(in: marks), ["c", "d"])
        XCTAssertEqual(OfflineLibrary(snapshot)?.obsoleteDownloads(in: marks), ["d"])
    }

    func testListenLaterSeparatesStreamingFromDownloadsAndPromotesOnlySavedSongs() throws {
        let preview = ["id": "yt:pending", "title": "Try me"]
        let later: [String: Any] = ["streamOnlyIds": ["a", "c"],
            "items": [["id": "a"], preview, ["id": "a"]],
            "videos": ["yt:owned": "b", "yt:source": "a"]]
        var data = snapshot
        data["listenLater"] = later
        let library = try XCTUnwrap(OfflineLibrary(data))
        XCTAssertEqual(library.tracks.map(\.id), ["b"])
        XCTAssertNil(library.savedSongs.match(["id": "a"]))
        XCTAssertEqual(library.savedSongs.match(["id": "yt:owned"])?["id"] as? String, "b")
        let batch = library.batch(marks: ["a": DownloadMark(state: "ready")], attempted: [], free: 4_000_000_000)
        XCTAssertEqual(batch.ready, 0)
        XCTAssertEqual(batch.songs.compactMap { $0["id"] as? String }, ["b"])
        var state = library.listenLater
        XCTAssertEqual(state.songs.compactMap { $0["id"] as? String }, ["a", "yt:pending"])
        XCTAssertTrue(state.contains(["id": "yt:source"]))
        XCTAssertFalse(state.canAdd(["id": "b"]))
        XCTAssertFalse(state.canAdd(["id": "yt:owned"]))
        XCTAssertTrue(state.canAdd(["id": "c"]))
        state.apply(preview, included: false)
        XCTAssertTrue(state.canAdd(preview))
        state.apply(preview, included: true)
        XCTAssertEqual(state.songs.first?["id"] as? String, "yt:pending")

        data["listenLater"] = ["streamOnlyIds": ["c"], "items": [preview], "videos": ["yt:source": "a"]]
        let promoted = try XCTUnwrap(OfflineLibrary(data))
        XCTAssertFalse(promoted.listenLater.contains(["id": "a"]))
        XCTAssertFalse(promoted.listenLater.canAdd(["id": "a"]))
        XCTAssertEqual(promoted.tracks.map(\.id), ["b", "a"])
    }

    func testListenLaterRejectsInvalidMembershipAndKnownPreviews() throws {
        var data = snapshot
        data["listenLater"] = ["streamOnlyIds": ["missing"], "items": [], "videos": [:]]
        XCTAssertNil(OfflineLibrary(data))
        data["listenLater"] = ["streamOnlyIds": [], "items": [["id":"a"]], "videos": [:]]
        XCTAssertNil(OfflineLibrary(data))
        data["listenLater"] = ["streamOnlyIds": [], "items": [], "videos": [:]]
        data["songs"] = [["id":"a", "artist":"Artist", "title":"Track", "duration":180]]
        let state = try XCTUnwrap(OfflineLibrary(data)).listenLater
        XCTAssertFalse(state.canAdd(["id":"yt:other", "artist":"artist", "title":"Track", "duration":181]))
        XCTAssertTrue(state.canAdd(["id":"yt:live", "artist":"artist", "title":"Track", "duration":280]))
    }
}

extension OfflineLibraryTests {
    private func labelledLibrary() throws -> OfflineLibrary {
        var response = snapshot
        response["labels"] = [
            ["name": "Rock", "id": "rock", "songCount": 2, "songIds": ["a", "b", "a"]],
            ["name": "Pop", "id": "pop", "songCount": 3, "songIds": ["b", "c"]],
            ["name": "Listen (M)", "id": "inbox", "songCount": 1, "songIds": ["a"]],
            ["name": "Rock again", "id": "rock", "songCount": 9, "songIds": ["c"]],
            ["name": "No members", "id": "empty", "songCount": 4],
            ["name": "Missing id", "songCount": 1, "songIds": ["a"]],
        ]
        return try XCTUnwrap(OfflineLibrary(response))
    }

    func testLabelChoicesCountDistinctMatchesDedupeAndFilterSources() throws {
        let library = try labelledLibrary()
        let rows = library.labelChoices(forSongIDs: ["a", "a", "b", "", "z", "b"])
        XCTAssertEqual(rows.compactMap { $0["id"] as? String }, ["rock", "pop", "empty"])
        XCTAssertEqual(rows.first?["contains"] as? Int, 2)
        XCTAssertEqual(rows.first?["matchedIds"] as? [String], ["a", "b"])
        XCTAssertEqual(rows.first?["songCount"] as? Int, 2)
        XCTAssertNil(rows.first?["songIds"])
        XCTAssertEqual(rows.dropFirst().first?["contains"] as? Int, 1)
        XCTAssertEqual(rows.dropFirst().first?["matchedIds"] as? [String], ["b"])
        XCTAssertEqual(rows.last?["contains"] as? Int, 0)
        XCTAssertEqual(rows.last?["matchedIds"] as? [String], [])
        XCTAssertTrue(library.labelChoices(forSongIDs: []).allSatisfy { $0["contains"] as? Int == 0 })
    }

    func testConfirmedLabelEditsFoldIntoLocalMembership() throws {
        var library = try labelledLibrary()
        library.applyLabelMembership(playlistID: "rock", songIDs: ["b", "b", "c"], added: true)
        XCTAssertEqual(library.labelMembers["rock"], ["a", "b", "c"])
        XCTAssertEqual(library.labels.first { $0["id"] as? String == "rock" }?["songCount"] as? Int, 3)
        library.applyLabelMembership(playlistID: "rock", songIDs: ["a", "missing"], added: false)
        XCTAssertEqual(library.labelMembers["rock"], ["b", "c"])
        XCTAssertEqual(library.labels.first { $0["id"] as? String == "rock" }?["songCount"] as? Int, 2)
        library.applyLabelMembership(playlistID: "unknown", songIDs: ["a"], added: true)
        XCTAssertNil(library.labelMembers["unknown"])
        library.registerCreatedLabel(id: "fresh", name: "Fresh")
        XCTAssertEqual(library.labelMembers["fresh"], [])
        library.registerCreatedLabel(id: "fresh", name: "Fresh again")
        XCTAssertEqual(library.labels.filter { $0["id"] as? String == "fresh" }.count, 1)
        XCTAssertEqual(library.labelChoices(forSongIDs: ["b"]).first?["id"] as? String, "fresh")
    }

    func testDownloadArrivalNeedsEveryResolvedIDInMatchedSubset() {
        XCTAssertTrue(OfflineLibrary.downloadArrived(matchedIDs: ["a", "b", "b"], requiredIDs: ["a", "b"]))
        XCTAssertFalse(OfflineLibrary.downloadArrived(matchedIDs: ["a"], requiredIDs: ["a", "b"]))
        XCTAssertFalse(OfflineLibrary.downloadArrived(matchedIDs: ["a", "b"], requiredIDs: []))
        XCTAssertFalse(OfflineLibrary.downloadArrived(matchedIDs: [], requiredIDs: ["a"]))
    }
}

extension OfflineLibraryTests {
    func testRemovalChecksSavedAlbumsAndRegularLabelsOnly() throws {
        var response = snapshot
        response["labels"] = [["name": "Listen (M)", "id": "inbox", "songIds": ["a"]],
                              ["name": "Rock", "id": "rock", "songIds": ["a", "b"]]]
        response["albums"] = [["id": "album"]]
        let library = try XCTUnwrap(OfflineLibrary(response))
        XCTAssertEqual(library.labelMembers, ["rock": Set(["a", "b"])])
        XCTAssertEqual(library.albumIDs, Set(["album"]))
    }
}
