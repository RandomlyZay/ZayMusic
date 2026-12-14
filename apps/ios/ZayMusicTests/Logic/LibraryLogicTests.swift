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


    private func legacyLibraryRows(_ rows: [[String: Any]], filter: String?, sort: String, text: String) -> [[String: Any]] {
        let needle = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let kept = rows.filter { row in
            let kind = row["browseKind"] as? String ?? ""
            if let filter, filter != "all", kind != filter, kind != "liked" { return false }
            guard !needle.isEmpty else { return true }
            let haystack = "\(row["name"] as? String ?? "") \(row["artist"] as? String ?? "")".lowercased()
            return haystack.contains(needle)
        }
        return kept.sorted { first, second in
            let firstLiked = first["browseKind"] as? String == "liked"
            let secondLiked = second["browseKind"] as? String == "liked"
            if firstLiked != secondLiked { return firstLiked }
            if !firstLiked, sort != "name" {
                let rank = { (row: [String: Any]) -> Int in
                    sort == "added"
                        ? self.legacyStamp(row["addedAt"])
                        : max(self.legacyStamp(row["addedAt"]), self.legacyStamp(row["playedAt"]))
                }
                let firstRank = rank(first)
                let secondRank = rank(second)
                if firstRank != secondRank { return firstRank > secondRank }
            }
            let firstName = (first["name"] as? String ?? rowTitle(first)).lowercased()
            let secondName = (second["name"] as? String ?? rowTitle(second)).lowercased()
            return firstName < secondName
        }
    }

    private func legacyStamp(_ value: Any?) -> Int {
        guard let value else { return 0 }
        if let number = value as? Int { return number }
        if let number = value as? Double { return Int(number) }
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text) ?? 0 }
        return 0
    }

    private func encodedRows(_ rows: [[String: Any]]) -> [String] {
        rows.map { encodeJSON($0, sorted: true) }
    }

    func testMatchesLegacyFilteringSortingAndTieOrder() {
        let input: [[String: Any]] = [
            ["id": "liked", "name": "Liked Songs", "browseKind": "liked", "addedAt": 0, "playedAt": 0],
            ["id": "p1", "name": "Road Trip", "browseKind": "playlists", "addedAt": 500, "playedAt": 900, "artist": "The Rivers"],
            ["id": "p2", "name": "road trip", "browseKind": "playlists", "addedAt": 500, "playedAt": 900],
            ["id": "a1", "name": "Morning", "browseKind": "albums", "addedAt": "700", "playedAt": 0],
            ["id": "a2", "value": "No Name", "browseKind": "albums", "addedAt": 700.0, "playedAt": 0],
            ["id": "art", "name": "Ångström", "browseKind": "artists", "addedAt": 100, "playedAt": 300],
            ["id": "other", "name": "", "browseKind": "", "addedAt": 0],
            ["id": "liked2", "name": "Another Liked", "browseKind": "liked", "addedAt": 999, "playedAt": 999],
            ["id": "p1", "name": "Duplicate id row", "browseKind": "playlists", "addedAt": 500, "playedAt": 900],
        ]
        for filter in [nil, "all", "playlists", "albums", "artists", ""] as [String?] {
            for sort in ["recent", "added", "name", "unknown"] {
                for text in ["", "  road  ", "RIVERS", "no name", "zzz"] {
                    XCTAssertEqual(
                        encodedRows(libraryRows(input, filter: filter, sort: sort, text: text)),
                        encodedRows(legacyLibraryRows(input, filter: filter, sort: sort, text: text)),
                        "filter=\(String(describing: filter)) sort=\(sort) text=\(text)"
                    )
                }
            }
        }
        XCTAssertTrue(libraryRows([], filter: nil, sort: "recent", text: "").isEmpty)
        XCTAssertTrue(libraryRows(input, filter: "albums", sort: "name", text: "road").isEmpty)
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
