import XCTest
@testable import ZayMusic

final class OfflineLibraryTests: XCTestCase {
    private let snapshot: [String: Any] = [
        "songs": [["id": "a"], ["id": "b", "starred": "1"], ["id": "c"]],
        "removed": ["d"], "singleIds": ["a", "b"], "revision": "one"
    ]
    func testBulkSyncLeavesRoomForPlayback() throws {
        let library = try XCTUnwrap(OfflineLibrary(snapshot, initialIDs: nil))
        let first = library.batch(marks: [:], attempted: [], free: 4_000_000_000, wifi: true, allowCellular: true)
        XCTAssertEqual(first.songs.compactMap { $0["id"] as? String }, ["b", "a"])
        let busy = ["a": DownloadMark(state: "downloading"), "b": DownloadMark(state: "downloading")]
        let next = library.batch(marks: busy, attempted: [], free: 4_000_000_000, wifi: true, allowCellular: true)
        XCTAssertTrue(next.songs.isEmpty)
    }

    func testInitialAndBulkWaitForWifi() throws {
        let initial = try XCTUnwrap(OfflineLibrary(snapshot, initialIDs: nil))
        XCTAssertTrue(initial.cellular.isEmpty)
        let next = try XCTUnwrap(OfflineLibrary(snapshot, initialIDs: ["a"]))
        let batch = next.batch(marks: [:], attempted: [], free: 4_000_000_000, wifi: false, allowCellular: true)
        XCTAssertEqual(batch.songs.compactMap { $0["id"] as? String }, ["b"])
        XCTAssertTrue(batch.wifiPending)
        XCTAssertTrue(next.batch(marks: [:], attempted: [], free: 4_000_000_000, wifi: false, allowCellular: false).songs.isEmpty)
    }

    func testPausedWifiBatchDoesNotBlockNewSingleOnCellular() throws {
        let library = try XCTUnwrap(OfflineLibrary(snapshot, initialIDs: ["a"]))
        let paused = ["a": DownloadMark(state: "downloading")]
        let next = library.batch(marks: paused, attempted: [], free: 4_000_000_000, wifi: false, allowCellular: true, limit: 1)
        XCTAssertTrue(next.wifiPending)
        XCTAssertEqual(next.songs.compactMap { $0["id"] as? String }, ["b"])
        XCTAssertTrue(library.batch(marks: paused, attempted: [], free: 4_000_000_000, wifi: true, allowCellular: true, limit: 1).songs.isEmpty)
    }

    func testLowSpaceAndRetriesDoNotEvictOrLoop() throws {
        let library = try XCTUnwrap(OfflineLibrary(snapshot, initialIDs: nil))
        let marks = ["a": DownloadMark(state: "ready")]
        let small = library.batch(marks: marks, attempted: [], free: 1_300_000_000, wifi: true, allowCellular: true)
        XCTAssertEqual(small.songs.compactMap { $0["id"] as? String }, ["b"])
        XCTAssertTrue(small.storageLimited)
        XCTAssertEqual(small.ready, 1)
        let retry = library.batch(marks: marks, attempted: ["b"], free: 4_000_000_000, wifi: true, allowCellular: true)
        XCTAssertEqual(retry.songs.compactMap { $0["id"] as? String }, ["c"])
        XCTAssertEqual(retry.failed, 1)
        XCTAssertTrue(library.batch(marks: [:], attempted: [], free: 850_000_000, wifi: true, allowCellular: true).songs.isEmpty)
        XCTAssertTrue(library.batch(marks: ["a": DownloadMark(state: "downloading")], attempted: [], free: 4_000_000_000,
                                    wifi: true, allowCellular: true, limit: 1).songs.isEmpty)
    }

    func testMalformedSnapshotNeverRemovesDownloads() {
        for bad in [["removed": ["a"]], ["songs": [["id": "a"], ["id": "a"]]], ["revision": ""], ["removed": false]] as [[String: Any]] {
            XCTAssertNil(OfflineLibrary(snapshot.merging(bad) { _, new in new }, initialIDs: nil))
        }
        XCTAssertNil(OfflineLibrary([:], initialIDs: nil))
        XCTAssertEqual(OfflineLibrary(snapshot, initialIDs: [])?.removed, ["d"])
    }
}

extension OfflineLibraryTests {
    func testCheckmarkFollowsMembershipThroughRemovalAndUndo() throws {
        let library = try XCTUnwrap(OfflineLibrary(snapshot, initialIDs: nil))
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
    func testOldAACUpgradesOnWifiAfterMissingSongsAndLeavesNativeM4AAlone() throws {
        let response: [String: Any] = [
            "songs": [["id": "old", "suffix": "opus"], ["id": "native", "suffix": "m4a"],
                      ["id": "new", "suffix": "opus"]],
            "revision": "v2", "removed": [String](), "singleIds": ["old", "new"]
        ]
        let library = try XCTUnwrap(OfflineLibrary(response, initialIDs: []))
        let marks = downloadMarks(["old": ["state": "ready", "m4a": true],
                                   "native": ["state": "ready", "m4a": true]])
        let mobile = library.batch(marks: marks, attempted: [], free: 5_000_000_000, wifi: false, allowCellular: true)
        XCTAssertEqual(mobile.songs.compactMap { $0["id"] as? String }, ["new"])
        XCTAssertTrue(mobile.wifiPending)
        XCTAssertEqual(mobile.ready, 2)
        let wifi = library.batch(marks: marks, attempted: [], free: 5_000_000_000, wifi: true, allowCellular: true)
        XCTAssertEqual(wifi.songs.compactMap { $0["id"] as? String }, ["new", "old"])
        XCTAssertEqual(wifi.upgrades, ["old"])
        let done = library.batch(marks: ["old": DownloadMark(state: "ready")],
                                 attempted: [], free: 5_000_000_000, wifi: true, allowCellular: true)
        XCTAssertTrue(done.upgrades.isEmpty)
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
