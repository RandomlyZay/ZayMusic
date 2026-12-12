import Foundation
import XCTest
@testable import ZayMusic

final class LogicTests: XCTestCase {
    func testRepeatedCatalogIDsRetainIdentityAcrossUnrelatedInserts() {
        let song = ["id": "a", "title": "Song"]
        let sameIDOtherKind = ["id": "a", "name": "Album", "browseKind": "albums"]
        let before = CatalogRow.entries([song, sameIDOtherKind, song], kind: "songs")
        let after = CatalogRow.entries([["id": "b"], song, sameIDOtherKind, song], kind: "songs")
        XCTAssertEqual(Set(before.map(\.id)).count, 3)
        XCTAssertEqual(before.map(\.id), after.dropFirst().map(\.id))
        XCTAssertEqual(after.map(\.index), [0, 1, 2, 3])
    }

    func testInvalidSectionRangesFallBackToTheWholeList() {
        let sections = CatalogSection.make([["title": "Broken", "start": 1, "count": Int.max]], rowCount: 2)
        XCTAssertEqual(sections.map(\.range), [0..<2])
    }

    func testServerAddressNeverKeepsCredentials() {
        XCTAssertNil(validatedServerAddress("https://user:secret@example.invalid"))
        XCTAssertNil(validatedServerAddress("https://user@example.invalid"))
        XCTAssertNil(validatedServerAddress("ftp://example.invalid"))
        XCTAssertNil(validatedServerAddress("https://example.invalid/?token=fake"))
        XCTAssertNil(validatedServerAddress("example.invalid"))
        XCTAssertEqual(validatedServerAddress("  https://example.invalid:8443/base  "), "https://example.invalid:8443/base")
    }
    func testStoredCredentialedServerIsDiscarded() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("https://user:secret@example.invalid", forKey: "server")
        XCTAssertEqual(configuredServer(defaults), defaultServerAddress)
        XCTAssertNil(defaults.string(forKey: "server"), "A credentialed address must not stay persisted")
        defaults.set("https://example.invalid", forKey: "server")
        XCTAssertEqual(configuredServer(defaults), "https://fedora-server.tailfc5dc.ts.net:8445")
        XCTAssertNil(defaults.string(forKey: "server"))
    }
    func testMixedRowsNeverBecomeSongsOrDownloads() {
        let rows: [[String: Any]] = [["id": "al", "browseKind": "albums"], ["id": "s1"], ["id": "ar", "browseKind": "artists"],
                                     ["id": "yt:v", "previewUrl": "/x"], ["id": "s2", "browseKind": "songs"], ["id": "na", "browseKind": "newAlbums"]]
        XCTAssertEqual(playableRows(rows).compactMap { $0["id"] as? String }, ["s1", "yt:v", "s2"])
        XCTAssertEqual(downloadableRows(rows).compactMap { $0["id"] as? String }, ["s1", "s2"])
        let context = playbackContext(rows, sections: [0..<3, 3..<6], selected: 4)
        XCTAssertEqual(context?.songs.compactMap { $0["id"] as? String }, ["yt:v", "s2"])
        XCTAssertEqual(context?.index, 1)
        XCTAssertNil(playbackContext(rows, sections: [], selected: 0), "Album rows are opened, not played")
        XCTAssertFalse(present(NSNull()), "JSON null must not read as a saved item")
    }
    func testSearchChipsKeepSectionsAndOrder() {
        let rows: [[String: Any]] = [["id": "s1"], ["id": "s2"], ["id": "al", "browseKind": "albums"], ["id": "ar", "browseKind": "artists"],
                                     ["id": "yt:v"], ["id": "na", "browseKind": "newAlbums"]]
        let sections: [[String: Any]] = [["title": "In your library", "start": 0, "count": 2], ["title": "Albums", "start": 2, "count": 1],
                                         ["title": "Artists", "start": 3, "count": 1], ["title": "New music", "start": 4, "count": 1], ["title": "New albums", "start": 5, "count": 1]]
        func ids(_ filter: String) -> [String] { filterSearch(rows, sections: sections, filter: filter).rows.compactMap { $0["id"] as? String } }
        XCTAssertEqual(ids("all").count, 6)
        XCTAssertEqual(ids("songs"), ["s1", "s2", "yt:v"])
        XCTAssertEqual(ids("albums"), ["al", "na"])
        XCTAssertEqual(ids("library"), ["s1", "s2", "al", "ar"])
        let albums = filterSearch(rows, sections: sections, filter: "albums").sections
        XCTAssertEqual(albums.compactMap { $0["title"] as? String }, ["Albums", "New albums"])
        XCTAssertEqual(albums.compactMap { $0["start"] as? Int }, [0, 1], "Filtered sections index the filtered rows")
        XCTAssertEqual(searchCorrection(["artist": "Fake Artist", "title": "Fake Song"]), "Fake Artist Fake Song")
        XCTAssertEqual(searchCorrection(" fake "), "fake")
    }
    func testPlaybackFailuresExplainOfflineAndPreviews() {
        let offline = NSError(domain: "AVFoundationErrorDomain", code: -11800, userInfo: [NSUnderlyingErrorKey: NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)])
        XCTAssertTrue(isOfflineError(offline))
        XCTAssertFalse(isOfflineError(NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse)))
        XCTAssertTrue(playbackFailureMessage(offline, preview: false, local: false).contains("isn't downloaded"))
        XCTAssertTrue(playbackFailureMessage(nil, preview: true, local: false).contains("play this version"))
        XCTAssertTrue(playbackFailureMessage(offline, preview: false, local: true).contains("downloaded file"))
    }
    func testManagementAndNavigationHelpers() {
        XCTAssertEqual(["queued", "running", "done", "failed", "cancelled"].map(jobBucket), ["active", "active", "done", "attention", "attention"])
        XCTAssertTrue(youtubeAttention(["configured": false], accessDenied: false).isEmpty)
        XCTAssertFalse(youtubeAttention(["configured": false], accessDenied: true).isEmpty)
        XCTAssertTrue(youtubeAttention([:], accessDenied: true).isEmpty)
        XCTAssertTrue(youtubeAccessDenied(page: "YouTube Playlists", message: "Response (HTTP 412)"))
        XCTAssertTrue(youtubeAccessDenied(page: "YouTube Playlists", message: "Server returned HTTP 412"))
        XCTAssertFalse(youtubeAccessDenied(page: "Jobs", message: "Server returned HTTP 412"))
        XCTAssertFalse(youtubeAccessDenied(page: "YouTube Playlists", message: "Server returned HTTP 502"))
        let song: [String: Any] = ["id": "s1", "album": "Fake album", "albumId": "al1", "artist": "Fake artist", "artistId": "ar1"]
        XCTAssertEqual(albumLink(song)?["id"] as? String, "al1")
        XCTAssertEqual(artistLink(song)?["name"] as? String, "Fake artist")
        XCTAssertNil(albumLink(["id": "yt:v", "albumId": "al1"]), "Previews have no library album")
        XCTAssertEqual(playContextValue(page: "Liked Songs", collection: [:])["kind"] as? String, "liked")
        XCTAssertTrue(playContextValue(page: "Home", collection: ["kind": "albums"]).isEmpty, "Home shelves have no collection")
    }
}
