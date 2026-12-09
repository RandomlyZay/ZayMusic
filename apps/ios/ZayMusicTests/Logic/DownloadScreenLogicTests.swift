import XCTest
@testable import ZayMusic

final class DownloadScreenLogicTests: XCTestCase {
    private func record(_ id: String, state: String, progress: Double = 0, error: String? = nil,
                        title: String? = nil, artist: String = "", album: String = "") -> [String: Any] {
        var song: [String: Any] = ["id": id, "title": title ?? id, "artist": artist, "album": album]
        let download: [String: Any] = ["state": state, "progress": progress, "error": error ?? NSNull()]
        song["download"] = download
        return ["song": ["id": id, "title": title ?? id, "artist": artist, "album": album],
                "state": state, "progress": progress, "error": error ?? NSNull()]
    }

    private func entry(_ id: String, state: String, title: String = "", artist: String = "", album: String = "") -> DownloadEntry {
        DownloadEntry(song: ["id": id, "title": title.isEmpty ? id : title, "artist": artist, "album": album],
                      download: ["state": state, "progress": 0, "error": NSNull()])
    }

    func testLiveMarksWinOverStoredRows() {
        let marks = downloadMarks([
            "a": ["state": "downloading", "progress": 0.5, "error": NSNull()],
            "b": ["state": "failed", "progress": 0.2, "error": "Download connection failed; retry."],
        ])
        let entries = downloadEntries([record("a", state: "ready", progress: 1),
                                       record("b", state: "queued"),
                                       ["song": ["title": "No id"]]], marks: marks)
        XCTAssertEqual(entries.map(\.id), ["a", "b"])
        XCTAssertEqual(entries[0].state, "downloading")
        XCTAssertEqual(entries[0].progress, 0.5)
        XCTAssertTrue(entries[0].active)
        XCTAssertEqual(entries[1].state, "failed")
        XCTAssertEqual(entries[1].error, "Download connection failed; retry.")
    }

    func testEntriesKeepTheirDownloadRecordForTheSharedMenu() {
        let entries = downloadEntries([record("a", state: "failed", error: "http")], marks: [:])
        let download = entries[0].row["download"] as? [String: Any]
        XCTAssertEqual(download?["state"] as? String, "failed")
        XCTAssertEqual(download?["error"] as? String, "http")
    }

    func testGroupsSkipCancelledAndUnknownStates() {
        let entries = [entry("a", state: "ready"), entry("b", state: "downloading"),
                       entry("c", state: "failed"), entry("d", state: "cancelled"), entry("e", state: "")]
        let groups = groupDownloads(entries)
        XCTAssertEqual(groups.active.map(\.id), ["b"])
        XCTAssertEqual(groups.failed.map(\.id), ["c"])
        XCTAssertEqual(groups.ready.map(\.id), ["a"])
        XCTAssertFalse(groups.isEmpty)
        XCTAssertTrue(groupDownloads([]).isEmpty)
    }

    func testSearchMatchesTitleArtistAndAlbum() {
        let entries = [entry("a", state: "ready", title: "Dawn", artist: "The Rivers", album: "Morning"),
                       entry("b", state: "ready", title: "Rain", artist: "Nightjar", album: "Evening")]
        XCTAssertEqual(searchDownloadEntries(entries, query: "  RIV ").map(\.id), ["a"])
        XCTAssertEqual(searchDownloadEntries(entries, query: "evening").map(\.id), ["b"])
        XCTAssertEqual(searchDownloadEntries(entries, query: "rain").map(\.id), ["b"])
        XCTAssertEqual(searchDownloadEntries(entries, query: "   ").map(\.id), ["a", "b"])
        XCTAssertTrue(searchDownloadEntries(entries, query: "zzz").isEmpty)
    }

    func testSortsAreCaseInsensitiveAndStable() {
        let entries = [entry("1", state: "ready", title: "beta", artist: "Zed", album: "Two"),
                       entry("2", state: "ready", title: "Alpha", artist: "amy", album: "One"),
                       entry("3", state: "ready", title: "Alpha", artist: "Amy", album: "One"),
                       entry("4", state: "ready", title: "gamma", artist: "Bob", album: "Three")]
        XCTAssertEqual(sortDownloadEntries(entries, by: .title).map(\.id), ["2", "3", "1", "4"])
        XCTAssertEqual(sortDownloadEntries(entries, by: .artist).map(\.id), ["2", "3", "4", "1"])
        XCTAssertEqual(sortDownloadEntries(entries, by: .album).map(\.id), ["2", "3", "4", "1"])
        XCTAssertEqual(sortDownloadEntries(entries, by: .recent).map(\.id), ["1", "2", "3", "4"])
    }

    func testArrangeSearchesThenSorts() {
        let entries = [entry("1", state: "ready", title: "Rain", artist: "B"),
                       entry("2", state: "ready", title: "Dawn", artist: "A"),
                       entry("3", state: "ready", title: "Rain again", artist: "A")]
        XCTAssertEqual(arrangeReadyDownloads(entries, query: "rain", sort: .artist).map(\.id), ["3", "1"])
        XCTAssertEqual(arrangeReadyDownloads(entries, query: "", sort: .title).map(\.id), ["2", "1", "3"])
    }

    func testPlainErrorsSayWhatHappened() {
        XCTAssertTrue(plainDownloadError("Server rejected the download.").contains("server couldn't send"))
        XCTAssertTrue(plainDownloadError("Could not store the downloaded file.").contains("space"))
        XCTAssertTrue(plainDownloadError("Download interrupted; retry.").contains("stopped"))
        XCTAssertTrue(plainDownloadError("Download connection failed; retry.").contains("connect"))
        XCTAssertEqual(plainDownloadError(nil), "The download didn't finish. Try again.")
        XCTAssertEqual(plainDownloadError("  "), "The download didn't finish. Try again.")
        XCTAssertEqual(plainDownloadError("something internal"), "The download didn't finish. Try again.")
    }

    func testStatusTextNeverClaimsFailureWhileWaiting() {
        XCTAssertEqual(downloadStatusText(progress: 0.5, waiting: false), "Downloading · 50%")
        XCTAssertEqual(downloadStatusText(progress: 0.004, waiting: false), "Downloading · 1%")
        XCTAssertEqual(downloadStatusText(progress: 0, waiting: false), "Waiting to download")
        XCTAssertEqual(downloadStatusText(progress: 0.5, waiting: true), "Waiting for Wi-Fi")
        XCTAssertEqual(downloadStatusText(progress: .nan, waiting: false), "Waiting to download")
    }

    func testCellularRuleOnlyBlocksOnCellularOrNoNetwork() {
        XCTAssertFalse(downloadWaitsForWiFi(cellularAllowed: true, pathIsCellular: true, pathSatisfied: true))
        XCTAssertFalse(downloadWaitsForWiFi(cellularAllowed: false, pathIsCellular: false, pathSatisfied: true))
        XCTAssertTrue(downloadWaitsForWiFi(cellularAllowed: false, pathIsCellular: true, pathSatisfied: true))
        XCTAssertTrue(downloadWaitsForWiFi(cellularAllowed: false, pathIsCellular: false, pathSatisfied: false))
    }

    func testStorageCopyAndCapacityBar() {
        let summary = downloadStorageSummary(used: 1_200_000_000, free: 48_000_000_000)
        XCTAssertTrue(summary.hasPrefix(ByteCountFormatter.string(fromByteCount: 1_200_000_000, countStyle: .file)))
        XCTAssertTrue(summary.contains(" used · "))
        XCTAssertTrue(summary.hasSuffix("free on this iPhone"))
        XCTAssertEqual(downloadCapacityFraction(used: 100, free: 300), 0.25, accuracy: 0.0001)
        XCTAssertEqual(downloadCapacityFraction(used: 0, free: 0), 0)
        XCTAssertEqual(downloadCapacityFraction(used: 10, free: 0), 1)
    }
}
