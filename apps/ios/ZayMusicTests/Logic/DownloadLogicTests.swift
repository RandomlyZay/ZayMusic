import XCTest
@testable import ZayMusic

final class DownloadLogicTests: XCTestCase {
    private let marks = downloadMarks([
        "a": ["state": "ready", "progress": 1.0, "error": NSNull()],
        "b": ["state": "downloading", "progress": 0.5, "error": NSNull()],
        "c": ["state": "failed", "progress": 0.2, "error": "transport"],
        "bad": "text",
    ])

    private func songs(_ ids: String...) -> [[String: Any]] { ids.map { ["id": $0] } }

    func testMarksKeepStateProgressAndReason() {
        XCTAssertEqual(marks["a"], DownloadMark(state: "ready", progress: 1))
        XCTAssertEqual(marks["b"]?.active, true)
        XCTAssertEqual(marks["c"]?.error, "transport")
        XCTAssertNil(marks["bad"])
    }

    func testCollectionIsReadyOnlyWhenEverySongIs() {
        XCTAssertEqual(collectionDownload(songs("a", "a"), marks: marks), .ready)
        XCTAssertEqual(collectionDownload(songs("a", "yt:preview"), marks: marks), .ready)
        XCTAssertEqual(collectionDownload(songs("a", "missing"), marks: marks), .none)
        XCTAssertEqual(collectionDownload(songs("a", "b"), marks: marks), .active(0.75))
        XCTAssertEqual(collectionDownload(songs("a", "c"), marks: marks), .none)
        XCTAssertEqual(collectionDownload([], marks: marks), .none)
    }

    func testPlayContextMatchesKindAndID() {
        XCTAssertTrue(samePlayContext(["kind": "albums", "id": "1", "name": "A"], ["kind": "albums", "id": "1"]))
        XCTAssertFalse(samePlayContext(["kind": "albums", "id": "1"], ["kind": "playlists", "id": "1"]))
        XCTAssertFalse(samePlayContext([:], [:]))
    }
}
