import XCTest
@testable import ZayMusic

final class ArtistPageTests: XCTestCase {
    private let popular = [["id": "yt:hit", "title": "Hit"]]
    private var overview: [String: Any] {
        ["context": ["remote": true], "hasMore": true, "topSongs": popular,
         "albums": [["browseId": "MPREalbum", "album": "Album", "browseKind": "newAlbums"]]]
    }

    private func extras(_ stage: ArtistPageStage, _ page: [String: Any]) -> [String: Any] {
        let value = stage.collection(page) {
            XCTFail("Remote artists should never read a second copy of the same tracks")
            return []
        }
        return value["extra"] as? [String: Any] ?? [:]
    }

    func testOnlineOverviewIsPlayableWhileReleasesLoad() {
        let result = extras(.overview, overview)
        XCTAssertEqual(result["artistReleasesPending"] as? Bool, true)
        XCTAssertEqual(result["artistReleasesFailed"] as? Bool, false)
        XCTAssertEqual(result["artistSongs"] as? [[String: String]], popular)
        let release = (result["artistAlbums"] as? [[String: Any]])?.first ?? [:]
        XCTAssertEqual(release["id"] as? String, "MPREalbum")
        XCTAssertEqual(release["title"] as? String, "Album")
        XCTAssertEqual(catalogRowKind(release, fallback: "albums"), "newAlbums")
    }

    func testSearchPreviewAndOfflineFailureDoNotShowAnEndlessSpinner() {
        let preview: [String: Any] = ["context": ["remote": true], "preview": true, "offline": true, "topSongs": popular]
        XCTAssertEqual(extras(.cached, preview)["artistReleasesPending"] as? Bool, true)
        let offline = extras(.overview, preview)
        XCTAssertEqual(offline["artistReleasesPending"] as? Bool, false)
        XCTAssertEqual(offline["artistReleasesFailed"] as? Bool, true)
        XCTAssertEqual(offline["artistSongs"] as? [[String: String]], popular)
        XCTAssertTrue(ArtistPageStage.cached.collection([:]) { [] }.isEmpty)
    }

    func testPartialExpansionKeepsReleasesAndShowsRetryUntilComplete() {
        let partial = extras(.expanded, overview)
        XCTAssertEqual(partial["artistReleasesFailed"] as? Bool, true)
        XCTAssertEqual(partial["artistReleasesPending"] as? Bool, false)
        XCTAssertEqual((partial["artistAlbums"] as? [[String: Any]])?.count, 1)
        var complete = overview
        complete["hasMore"] = false
        for stage in [ArtistPageStage.overview, .expanded, .cached] {
            let result = extras(stage, complete)
            XCTAssertEqual(result["artistReleasesPending"] as? Bool, false)
            XCTAssertEqual(result["artistReleasesFailed"] as? Bool, false)
        }
    }

    func testLatePopularListIsIndependentOfReleaseReadiness() {
        var page = overview
        page["popularPending"] = true
        XCTAssertFalse(ArtistPageStage.needsPopular(page))
        page["hasMore"] = false
        let visible = ArtistPageStage.expanded.collection(page) { [] }
        XCTAssertTrue(ArtistPageStage.needsPopular(visible))
        let extra = extras(.expanded, page)
        XCTAssertEqual(extra["artistReleasesFailed"] as? Bool, false)
        XCTAssertEqual(extra["artistReleasesPending"] as? Bool, false)
        XCTAssertEqual(extra["artistSongs"] as? [[String: String]], popular)
        page["offline"] = true
        XCTAssertFalse(ArtistPageStage.needsPopular(page))
        page["offline"] = false
        page["popularPending"] = false
        XCTAssertFalse(ArtistPageStage.needsPopular(page))
    }

    func testLibraryQueueIsDistinctFromPopularSongs() {
        let library = [["id": "one"], ["id": "two"]]
        let page = ArtistPageStage.overview.collection(["topSongs": [library[1]]]) { library }
        XCTAssertEqual(page["rows"] as? [[String: String]], [library[1]])
        let extra = page["extra"] as? [String: Any]
        XCTAssertEqual(extra?["artistSongs"] as? [[String: String]], library)
        XCTAssertEqual(extra?["artistReleasesPending"] as? Bool, false)
    }

    func testFirstVisitUsesSyncWithoutASecondCacheReadAndCanRecoverOffline() {
        let songs = [["id": "first"], ["id": "hit"]]
        var preview: [String: Any] = ["topSongs": [songs[1]], "preview": true, "previewSongs": songs]
        let saved = extras(.cached, preview)
        XCTAssertEqual(saved["artistSongs"] as? [[String: String]], songs)
        XCTAssertEqual(saved["artistReleasesPending"] as? Bool, true)
        preview["offline"] = true
        let offline = extras(.overview, preview)
        XCTAssertEqual(offline["artistSongs"] as? [[String: String]], songs)
        XCTAssertEqual(offline["artistReleasesPending"] as? Bool, false)
        XCTAssertEqual(offline["artistReleasesFailed"] as? Bool, true)
    }
}
