import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import ZayMusic

final class DownloadLogicTests: XCTestCase {
    private let marks = downloadMarks([
        "a": ["state": "ready", "progress": 1.0, "error": NSNull()],
        "b": ["state": "downloading", "progress": 0.5, "error": NSNull()],
        "c": ["state": "failed", "progress": 0.2, "error": "transport"],
        "bad": "text",
    ])

    private func songs(_ ids: String...) -> [[String: Any]] { ids.map { ["id": $0] } }

    func testPauseSurvivesRelaunchAndDoesNotStackSuspensions() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(DownloadPause.load(defaults))
        DownloadPause.save(true, to: defaults)
        let restored = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertTrue(DownloadPause.load(restored))
        XCTAssertEqual(DownloadPause.action(for: .running, paused: true), .suspend)
        XCTAssertEqual(DownloadPause.action(for: .suspended, paused: true), .none)
        DownloadPause.save(false, to: restored)
        XCTAssertFalse(DownloadPause.load(defaults))
        XCTAssertEqual(DownloadPause.action(for: .suspended, paused: false), .resume)
        XCTAssertEqual(DownloadPause.action(for: .running, paused: false), .none)
        XCTAssertEqual(DownloadPause.action(for: .completed, paused: true), .none)
        XCTAssertEqual(DownloadPause.action(for: .canceling, paused: false), .none)
    }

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
