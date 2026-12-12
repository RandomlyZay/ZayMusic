import XCTest
@testable import ZayMusic

final class OfflineLibraryTests: XCTestCase {
    private let snapshot: [String: Any] = [
        "songs": [["id": "a"], ["id": "b", "starred": "1"], ["id": "c"]],
        "removed": ["d"], "singleIds": ["a", "b"], "revision": "one"
    ]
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
