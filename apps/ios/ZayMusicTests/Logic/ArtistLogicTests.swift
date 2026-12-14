import XCTest
@testable import ZayMusic

final class ArtistLogicTests: XCTestCase {
    func testMonthlyListenersAreShownAsRealFacts() {
        XCTAssertEqual(artistListenersLabel("70.6M"), "70.6M monthly listeners")
        XCTAssertEqual(artistListenersLabel(" 1.2M monthly listeners "), "1.2M monthly listeners")
        XCTAssertEqual(artistListenersLabel("125K MONTHLY LISTENERS"), "125K MONTHLY LISTENERS")
        XCTAssertNil(artistListenersLabel(nil))
        XCTAssertNil(artistListenersLabel("   "))
    }

    func testHeaderMetaKeepsLibraryAndRemoteCountsSeparate() {
        let local: [String: Any] = ["albumCount": 4]
        XCTAssertEqual(artistMetaText(context: local, hasCopy: true, releaseCount: 4, songCount: 8), "4 releases")
        XCTAssertEqual(artistMetaText(context: local, hasCopy: true, releaseCount: 0, songCount: 8), "4 releases",
                       "The known count stays put while releases stream in")
        XCTAssertEqual(artistMetaText(context: [:], hasCopy: true, releaseCount: 1, songCount: 1), "1 release")
        XCTAssertEqual(artistMetaText(context: [:], hasCopy: true, releaseCount: 0, songCount: 1, pending: true), "",
                       "A pending library artist never flashes 0 releases")
        XCTAssertEqual(artistMetaText(context: [:], hasCopy: true, releaseCount: 0, songCount: 1), "0 releases")
        let remote: [String: Any] = ["remote": true, "monthlyListeners": "2.5M"]
        XCTAssertEqual(artistMetaText(context: remote, hasCopy: true, releaseCount: 0, songCount: 1),
                       "2.5M monthly listeners · 1 song")
        XCTAssertEqual(artistMetaText(context: remote, hasCopy: true, releaseCount: 0, songCount: 5),
                       "2.5M monthly listeners · 5 songs")
        XCTAssertEqual(artistMetaText(context: remote, hasCopy: false, releaseCount: 0, songCount: 5),
                       "2.5M monthly listeners")
    }

    func testReleaseRowsNormalizeAlbumTitlesAndBrowseIDs() {
        let rows = artistReleaseRows([
            ["browseId": "MPR1", "album": "Remote album", "year": 2026, "browseKind": "newAlbums"],
            ["id": "local-1", "title": "Local album", "name": "Ignored name"],
            ["id": "local-2", "name": "Named album"],
        ])
        XCTAssertEqual(rows.compactMap { $0["id"] as? String }, ["MPR1", "local-1", "local-2"])
        XCTAssertEqual(rows.compactMap { $0["title"] as? String }, ["Remote album", "Local album"])
        XCTAssertEqual(rows.compactMap { $0["name"] as? String }, ["Ignored name", "Named album"])
        XCTAssertEqual(rows[0]["browseKind"] as? String, "newAlbums", "Remote kind stays with the row")
        XCTAssertEqual(artistReleaseTitle(["album": "Only album"]), "Only album")
        XCTAssertEqual(artistReleaseTitle(["title": "Title", "album": "Album"]), "Title")
        XCTAssertEqual(artistReleaseTitle([:]), "Untitled")
    }

    func testReleaseSubtitlesUseYearAndTypeInsteadOfArtist() {
        XCTAssertEqual(artistReleaseSubtitle(["year": 2026, "songCount": 10], shelf: .albums), "2026 · Album")
        XCTAssertEqual(artistReleaseSubtitle(["releaseDate": ["year": 2025]], shelf: .albums), "2025 · Album")
        XCTAssertEqual(artistReleaseSubtitle(["songCount": 10], shelf: .albums), "Album")
        XCTAssertEqual(artistReleaseSubtitle(["year": 2024], shelf: .singles), "2024 · Single")
        XCTAssertEqual(artistReleaseSubtitle(["year": 2023, "songCount": 2], shelf: .singles), "2023 · EP")
        XCTAssertEqual(artistReleaseSubtitle(["year": 2022, "releaseTypes": ["single"], "songCount": 2], shelf: .singles),
                       "2022 · Single")
        XCTAssertEqual(artistReleaseSubtitle(["year": 2021, "releaseTypes": ["EP"], "songCount": 4], shelf: .singles),
                       "2021 · EP")
        XCTAssertEqual(artistReleaseSubtitle(["year": "2020"], shelf: .albums), "2020 · Album")
        XCTAssertEqual(artistReleaseSubtitle(["year": 0, "releaseTypes": "album"], shelf: .albums), "Album")
    }

    func testDiscographySearchKeepsProviderOrder() {
        let releases: [[String: Any]] = [
            ["id": "a", "title": "Blue Train", "artist": "Artist", "year": 2026],
            ["id": "b", "title": "Red Lines", "artist": "Artist", "year": 2025],
            ["id": "c", "album": "Blue Moon", "artist": "Guest", "year": 2024],
        ]
        XCTAssertEqual(filteredArtistReleases(releases, query: "  ").compactMap { $0["id"] as? String }, ["a", "b", "c"])
        XCTAssertEqual(filteredArtistReleases(releases, query: "blue").compactMap { $0["id"] as? String }, ["a", "c"])
        XCTAssertEqual(filteredArtistReleases(releases, query: "guest").compactMap { $0["id"] as? String }, ["c"])
        XCTAssertEqual(filteredArtistReleases(releases, query: "2025").compactMap { $0["id"] as? String }, ["b"])
        XCTAssertTrue(filteredArtistReleases(releases, query: "missing").isEmpty)
    }

    func testShelfCopyAndFallbackKinds() {
        XCTAssertEqual(ArtistReleaseShelf.albums.title, "Albums")
        XCTAssertEqual(ArtistReleaseShelf.singles.title, "Singles & EPs")
        XCTAssertEqual(ArtistReleaseShelf.albums.fallbackKind, "albums")
        XCTAssertEqual(ArtistReleaseShelf.singles.fallbackKind, "albums")
    }
}
