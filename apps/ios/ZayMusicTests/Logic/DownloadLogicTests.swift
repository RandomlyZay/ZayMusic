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

    func testMarksParsePriorFormatsAndTreatRetainedAsPlayable() {
        let marks = downloadMarks([
            "aac": ["state": "ready", "m4a": true],
            "mp4": ["state": "ready", "mp4": true],
            "moving": ["state": "downloading", "progress": 0.4, "mp4": true, "retained": true],
            "new": ["state": "downloading", "progress": 0.5],
            "broken": ["state": "failed", "error": "transport", "m4a": true, "retained": true],
            "cancelled": ["state": "cancelled", "retained": true],
        ])
        XCTAssertTrue(marks["aac"]?.m4a ?? false)
        XCTAssertTrue(marks["mp4"]?.mp4 ?? false)
        let moving = marks["moving"]
        XCTAssertEqual(moving?.ready, true)
        XCTAssertEqual(moving?.playable, true)
        XCTAssertEqual(moving?.active, true)
        let broken = marks["broken"]
        XCTAssertEqual(broken?.ready, true)
        XCTAssertEqual(broken?.failed, true)
        XCTAssertEqual(marks["cancelled"]?.ready, true)
        // Old copies remain playable for collection toggles while a replacement runs.
        XCTAssertEqual(collectionDownload(songs("moving"), marks: marks), .ready)
        XCTAssertEqual(collectionDownload(songs("broken"), marks: marks), .ready)
        XCTAssertEqual(collectionDownload(songs("moving", "new"), marks: marks), .active(0.75))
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
