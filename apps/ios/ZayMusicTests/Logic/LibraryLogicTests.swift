import Foundation
import XCTest
@testable import ZayMusic

final class LibraryLogicTests: XCTestCase {
    private var rows: [[String: Any]] {
        [
            ["id": "liked", "name": "Liked Songs", "browseKind": "liked", "addedAt": Int.max, "playedAt": 0],
            ["id": "pl-1", "name": "Road trip", "browseKind": "playlists", "addedAt": 500, "playedAt": 900],
            ["id": "al-1", "name": "Morning", "browseKind": "albums", "artist": "The Rivers", "addedAt": 800, "playedAt": 0],
            ["id": "ar-1", "name": "The Rivers", "browseKind": "artists", "addedAt": 100, "playedAt": 0],
        ]
    }

    private func ids(_ rows: [[String: Any]]) -> [String] {
        rows.compactMap { $0["id"] as? String }
    }

    func testChipsKeepLikedSongsPinned() {
        XCTAssertEqual(ids(libraryRows(rows, filter: "albums", sort: "recent", text: "")), ["liked", "al-1"])
        XCTAssertEqual(ids(libraryRows(rows, filter: "playlists", sort: "recent", text: "")), ["liked", "pl-1"])
        XCTAssertEqual(ids(libraryRows(rows, filter: "artists", sort: "recent", text: "")), ["liked", "ar-1"])
        XCTAssertEqual(ids(libraryRows(rows, filter: nil, sort: "recent", text: "")).count, 4)
        XCTAssertEqual(ids(libraryRows(rows, filter: "all", sort: "recent", text: "")).count, 4)
    }

    func testSortOrdersByRecencyThenName() {
        XCTAssertEqual(ids(libraryRows(rows, filter: nil, sort: "recent", text: "")), ["liked", "pl-1", "al-1", "ar-1"])
        XCTAssertEqual(ids(libraryRows(rows, filter: nil, sort: "added", text: "")), ["liked", "al-1", "pl-1", "ar-1"])
        XCTAssertEqual(ids(libraryRows(rows, filter: nil, sort: "name", text: "")), ["liked", "al-1", "pl-1", "ar-1"])
    }

    func testSearchMatchesNameOrArtist() {
        XCTAssertEqual(ids(libraryRows(rows, filter: nil, sort: "recent", text: "RIVERS")), ["al-1", "ar-1"])
        XCTAssertEqual(ids(libraryRows(rows, filter: nil, sort: "recent", text: "  liked  ")), ["liked"])
        XCTAssertTrue(libraryRows(rows, filter: "albums", sort: "name", text: "road trip").isEmpty)
    }

    func testEmptyStatesAreSpecific() {
        XCTAssertEqual(libraryEmptyState(filter: "playlists", text: ""),
                       ListEmptyState(title: "No labels yet", message: "Choose + on a song to give it a label.", action: .newPlaylist))
        XCTAssertEqual(libraryEmptyState(filter: "albums", text: "").action, .search)
        XCTAssertEqual(libraryEmptyState(filter: nil, text: "").title, "")
        XCTAssertEqual(libraryEmptyState(filter: nil, text: "").action, .newPlaylist)
        let noMatch = libraryEmptyState(filter: "artists", text: "zzz")
        XCTAssertEqual(noMatch.title, "No matches in Your Library")
        XCTAssertEqual(noMatch.action, .none)
    }

    func testBrowseListEmptyCopyIsSpecificPerPage() {
        let pages = ["All Albums", "All Artists", "Songs", "Genres", "Playlists", "Albums", "Artists", "Recently Added"]
        let titles = pages.map { catalogListEmptyState(page: $0).title }
        XCTAssertEqual(Set(titles).count, pages.count, "Every browse page says something of its own")
        XCTAssertFalse(titles.contains("Nothing here yet"))
        XCTAssertEqual(catalogListEmptyState(page: "Unknown page").title, "Nothing here yet")
        XCTAssertEqual(catalogListEmptyState(page: "All Albums").message, "Albums you save appear here.")
    }

    func testCreatedPlaylistIDReadsBothShapes() {
        XCTAssertEqual(createdPlaylistID(["playlist": ["id": "pl-9"]]), "pl-9")
        XCTAssertEqual(createdPlaylistID(["id": "pl-8"]), "pl-8")
        XCTAssertEqual(createdPlaylistID(["playlist": ["id": ""]]), nil)
        XCTAssertNil(createdPlaylistID([:]))
        XCTAssertNil(createdPlaylistID(nil))
    }
}
