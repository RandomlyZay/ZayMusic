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
