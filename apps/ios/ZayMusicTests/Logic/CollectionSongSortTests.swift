import XCTest
@testable import ZayMusic

final class CollectionSongSortTests: XCTestCase {
    private let songs: [[String: Any]] = [
        ["id": "a", "title": "Track 12", "artist": "Sól", "album": "Night", "playlistIndex": 0],
        ["id": "b", "title": "Track 2", "artist": "Aster", "album": "Écho", "playlistIndex": 1],
        ["id": "a", "title": "Track 12", "artist": "Sól", "album": "Night", "playlistIndex": 2],
        ["id": "c", "title": "Night", "playlistIndex": 3],
    ]

    func testSearchMatchesTitleArtistAndAlbumAndKeepsOccurrences() {
        let original = CollectionSongSort.custom.entries(songs, matching: "", liked: false)
        let matching = CollectionSongSort.custom.entries(songs, matching: " Sol ", liked: false)
        XCTAssertEqual(matching.map(\.id), [original[0].id, original[2].id])
        XCTAssertEqual(matching.map(\.index), [0, 1])
        XCTAssertEqual(matching.compactMap { $0.value["playlistIndex"] as? Int }, [0, 2])
        XCTAssertEqual(CollectionSongSort.custom.entries(songs, matching: "night", liked: false).map(\.id.item), ["a", "a", "c"])
        XCTAssertEqual(CollectionSongSort.custom.entries(songs, matching: "echo", liked: false).map(\.id.item), ["b"])
    }

    func testTextSortIsNaturalStableAndPutsMissingCreditsLast() {
        XCTAssertEqual(CollectionSongSort.title.entries(songs, matching: "", liked: false).map(\.id.item), ["c", "b", "a", "a"])
        for sort in [CollectionSongSort.artist, .album] {
            let result = sort.entries(songs, matching: "", liked: false)
            XCTAssertEqual(result.map(\.id.item), ["b", "a", "a", "c"])
            XCTAssertEqual(result.compactMap { $0.value["playlistIndex"] as? Int }, [1, 0, 2, 3])
        }
    }

    func testRecentlyAddedUsesPlaylistAndLikeDates() {
        let dated: [[String: Any]] = [
            ["id": "a", "created": "2026-01-01T00:00:00Z", "starred": "2026-11-05T10:00:00.100Z"],
            ["id": "b", "created": "2026-01-05T00:00:00Z", "starred": "2026-11-05T10:00:00Z"],
            ["id": "c", "addedAt": 1_778_844_585_000, "created": "2025-01-01T00:00:00Z"],
            ["id": "d", "created": "unknown"],
        ]
        let sort = CollectionSongSort.recentlyAdded
        XCTAssertEqual(sort.entries(dated, matching: "", liked: false).map(\.id.item), ["c", "b", "a", "d"])
        XCTAssertEqual(sort.entries(dated, matching: "", liked: true).map(\.id.item), ["a", "b", "c", "d"])
    }

    func testPlaylistMoveTranslatesSwiftUIInsertionOffsets() {
        XCTAssertEqual(playlistMoveTarget(from: 0, destination: 4, count: 4), 3)
        XCTAssertEqual(playlistMoveTarget(from: 3, destination: 0, count: 4), 0)
        XCTAssertNil(playlistMoveTarget(from: 2, destination: 3, count: 4))
        XCTAssertNil(playlistMoveTarget(from: 3, destination: 5, count: 4))
    }
}
