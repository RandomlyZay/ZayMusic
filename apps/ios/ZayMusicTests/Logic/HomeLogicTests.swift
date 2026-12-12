import XCTest
@testable import ZayMusic

final class HomeLogicTests: XCTestCase {
    func testGreetingFollowsTheLocalHour() {
        XCTAssertEqual(homeGreeting(hour: 5), "Good morning")
        XCTAssertEqual(homeGreeting(hour: 9), "Good morning")
        XCTAssertEqual(homeGreeting(hour: 11), "Good morning")
        XCTAssertEqual(homeGreeting(hour: 12), "Good afternoon")
        XCTAssertEqual(homeGreeting(hour: 17), "Good afternoon")
        XCTAssertEqual(homeGreeting(hour: 18), "Good evening")
        XCTAssertEqual(homeGreeting(hour: 23), "Good evening")
        XCTAssertEqual(homeGreeting(hour: 4), "Good evening")
        XCTAssertEqual(homeGreeting(hour: 0), "Good evening")
    }

    func testGreetingAcceptsHoursOutsideOneDay() {
        XCTAssertEqual(homeGreeting(hour: 24), "Good evening")
        XCTAssertEqual(homeGreeting(hour: 29), "Good morning")
        XCTAssertEqual(homeGreeting(hour: -1), "Good evening")
        XCTAssertEqual(homeGreeting(hour: -19), "Good morning")
    }

    func testShelvesKeepTheCoreOrderAndHideEmptyOnes() {
        let extra: [String: Any] = ["shelves": [
            ["id": "recentlyPlayedCollections", "title": "Recently played collections", "kind": "collections",
             "items": [["id": "al-1", "browseKind": "albums"]]],
            ["id": "recentlyAddedAlbums", "title": "Recently added albums", "kind": "collections", "items": []],
            ["id": "topSongs", "title": "Your top songs", "kind": "songs", "items": [["id": "s-1"], ["id": "s-2"]]],
            ["id": "unknown", "title": "Unknown", "kind": "albums", "items": [["id": "x"]]],
            ["title": "Missing id", "kind": "songs", "items": [["id": "s-3"]]],
        ]]
        XCTAssertEqual(homeShelves(extra).map(\.id), ["recentlyPlayedCollections", "topSongs"])
        XCTAssertEqual(homeShelves(extra).map(\.kind), ["collections", "songs"])
        XCTAssertEqual(homeShelves([:]).count, 0)
        XCTAssertEqual(homeShelves(["shelves": "not a list"]).count, 0)
    }

    func testSongPagesHoldThreeRowsAndCoverEverySong() {
        XCTAssertEqual(homeSongPages(0), [])
        XCTAssertEqual(homeSongPages(1), [0..<1])
        XCTAssertEqual(homeSongPages(3), [0..<3])
        XCTAssertEqual(homeSongPages(4), [0..<3, 3..<4])
        XCTAssertEqual(homeSongPages(8), [0..<3, 3..<6, 6..<8])
        XCTAssertEqual(homeSongPages(2, rowsPerPage: 0), [0..<1, 1..<2])
        XCTAssertEqual(homeSongPages(7).flatMap { Array($0) }, Array(0..<7))
    }
}

extension HomeLogicTests {
    func testHomePinsLikedAndOneLabelWithoutRepeatingIt() {
        let albums = (1...12).map { ["kind": "albums", "id": String($0)] }
        let labels = [["id": "1", "name": "Mix"], ["id": "2", "name": "Favorites"]]
        let shortcuts = quickPlayItems(recent: albums, labels: labels)
        XCTAssertEqual(shortcuts.count, 6)
        XCTAssertEqual(shortcuts.compactMap { $0["kind"] as? String }.prefix(3), ["liked", "playlists", "albums"])
        let repeats = quickPlayItems(recent: [["kind": "playlists", "id": "2", "name": "Old name"]], labels: labels)
        XCTAssertEqual(repeats.compactMap { $0["name"] as? String }, ["Liked Songs", "Favorites", "Mix"])
    }

    func testHomePrioritizesRecentlyPlayedOverSecondaryShelves() {
        let sections: [[String: Any]] = ["topSongs", "recentlyPlayedCollections", "rediscover", "recentlyPlayedSongs", "recentlyAddedAlbums"].map {
            ["id": $0, "title": $0, "kind": "songs", "items": [["id": "one"]]]
        }
        XCTAssertEqual(listeningShelves(["shelves": sections]).map(\.id), ["recentlyPlayedSongs", "rediscover", "topSongs"])
    }
}
