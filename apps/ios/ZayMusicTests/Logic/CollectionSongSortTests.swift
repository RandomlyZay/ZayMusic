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

    func testLargeListUsesTheSameOrderForDisplayWarmupAndPlayback() async throws {
        let worker = CollectionSongWorker()
        var rows: [[String: Any]] = (0..<900).map {
            ["id": "yt:\($0 % 300)", "title": "Track \(900 - $0)", "artist": $0 % 2 == 0 ? "Even" : "Odd",
             "playlistIndex": $0]
        }
        rows.insert(["browseKind": "albums", "id": "album", "title": "Even"], at: 10)
        let order = CollectionOrder(revision: 4, sort: .title, query: "Even", liked: false)
        let result = await worker.prepare(order, rows: rows)
        let list = try XCTUnwrap(result)
        XCTAssertEqual(list.entries.count, 450)
        XCTAssertEqual(list.entries.map(\.index), Array(0..<450))
        XCTAssertEqual(list.entries.map(\.id.item), list.songs.compactMap { $0["id"] as? String })
        XCTAssertEqual(list.warmIDs, ["yt:298", "yt:296"])
        XCTAssertEqual(list.entries.first?.id.occurrence, 2)
        XCTAssertEqual(list.songs.first?["playlistIndex"] as? Int, 898)
        let changed = CollectionOrder(revision: 5, sort: .title, query: "Even", liked: false)
        XCTAssertNotEqual(changed, list.order)
        rows[0]["title"] = "First"
        let updated = await worker.prepare(changed, rows: rows)
        XCTAssertEqual(updated?.songs.first?["playlistIndex"] as? Int, 0)
    }

    func testCancelledSortDoesNotDeliverRows() async {
        let worker = CollectionSongWorker()
        let order = CollectionOrder(revision: 1, sort: .title, query: "", liked: false)
        let task = Task { [songs] in
            withUnsafeCurrentTask { $0?.cancel() }
            return await worker.prepare(order, rows: songs)
        }
        let result = await task.value
        XCTAssertNil(result)
    }


    private func legacyEntries(_ sort: CollectionSongSort, _ songs: [[String: Any]], matching query: String, liked: Bool) -> [CatalogRow] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = CatalogRow.entries(songs, kind: "songs").filter { entry in
            if query.isEmpty { return true }
            let fields = [rowTitle(entry.value), entry.value["artist"] as? String, entry.value["album"] as? String]
            return fields.compactMap { $0 }.contains { $0.localizedStandardContains(query) }
        }
        let ordered: [CatalogRow]
        switch sort {
        case .custom:
            ordered = matches
        case .recentlyAdded:
            let dates = matches.map { legacyDate($0.value, liked: liked) }
            ordered = matches.indices.sorted { lhs, rhs in
                let first = dates[lhs]
                let second = dates[rhs]
                if first == second { return lhs < rhs }
                return (first ?? .distantPast) > (second ?? .distantPast)
            }.map { matches[$0] }
        case .title, .artist, .album:
            ordered = matches.sorted {
                let first = legacySortText(sort, $0.value)
                let second = legacySortText(sort, $1.value)
                if first.isEmpty != second.isEmpty { return !first.isEmpty }
                let order = first.localizedStandardCompare(second)
                return order == .orderedSame ? $0.index < $1.index : order == .orderedAscending
            }
        }
        return ordered.enumerated().map { index, entry in
            CatalogRow(id: entry.id, index: index, value: entry.value)
        }
    }

    private func legacySortText(_ sort: CollectionSongSort, _ song: [String: Any]) -> String {
        sort == .title ? rowTitle(song) : song[sort.rawValue] as? String ?? ""
    }

    private func legacyDate(_ song: [String: Any], liked: Bool) -> Date? {
        let fields = liked ? ["starred", "created"] : ["addedAt", "created"]
        for field in fields {
            if let timestamp = song[field] as? NSNumber {
                let time = timestamp.doubleValue
                if time.isFinite, time > 0 {
                    return Date(timeIntervalSince1970: time >= 1e11 ? time / 1_000 : time)
                }
            }
            if let text = song[field] as? String {
                if let date = try? Date(text, strategy: .iso8601) { return date }
                if let date = try? Date(text, strategy: .iso8601.time(includingFractionalSeconds: true)) { return date }
            }
        }
        return nil
    }

    private func signature(_ rows: [CatalogRow]) -> [String] {
        rows.map { entry in
            let encoded = encodeJSON(entry.value, sorted: true)
            return "\(entry.id.kind)|\(entry.id.item)|\(entry.id.occurrence)|\(entry.index)|\(encoded)"
        }
    }

    func testMatchesLegacyOrderAndIdentityForEverySort() {
        let input: [[String: Any]] = [
            ["id": "dup", "title": "Track 12", "artist": "Sól", "album": "Night", "playlistIndex": 0],
            ["id": "dup", "title": "Beta", "artist": "Aster", "album": "Écho", "playlistIndex": 1],
            ["id": "dup", "title": "Beta", "artist": "Aster", "album": "Écho", "playlistIndex": 2],
            ["id": "x", "name": "No title", "playlistIndex": 3],
            ["title": "Missing id", "artist": "Sól", "playlistIndex": 4],
            ["id": "y", "title": "track 2", "artist": "Ångström", "album": "Night", "created": "2026-01-01T00:00:00Z", "starred": "2026-11-05T10:00:00.100Z", "playlistIndex": 5],
            ["id": "z", "title": "Track 10", "album": "Night", "addedAt": 1_778_844_585_000, "playlistIndex": 6],
            ["id": "z", "title": "Track 10", "album": "Night", "addedAt": "2026-02-01T00:00:00Z", "playlistIndex": 7],
            ["id": "u", "title": "Écho", "artist": "", "album": "", "starred": "2026-01-01T00:00:00Z", "playlistIndex": 8],
        ]
        for sort in CollectionSongSort.allCases {
            for query in ["", "  beta ", "SOL", "night", "echo", "missing", "zzz"] {
                for liked in [false, true] {
                    let expected = signature(legacyEntries(sort, input, matching: query, liked: liked))
                    let actual = signature(sort.entries(input, matching: query, liked: liked))
                    XCTAssertEqual(actual, expected, "\(sort) query=\(query) liked=\(liked)")
                }
            }
        }
    }

    func testFilteredDuplicateKeepsItsOriginalOccurrenceAndEmptyInputsStayEmpty() {
        let input: [[String: Any]] = [
            ["id": "dup", "title": "Alpha"],
            ["id": "dup", "title": "Beta"],
        ]
        let onlySecond = CollectionSongSort.custom.entries(input, matching: "Beta", liked: false)
        XCTAssertEqual(onlySecond.count, 1)
        XCTAssertEqual(onlySecond.first?.id.item, "dup")
        XCTAssertEqual(onlySecond.first?.id.occurrence, 1)
        XCTAssertEqual(onlySecond.first?.index, 0)
        for sort in CollectionSongSort.allCases {
            XCTAssertTrue(sort.entries([], matching: "", liked: false).isEmpty)
            XCTAssertTrue(sort.entries([], matching: "x", liked: true).isEmpty)
        }
    }

    func testPlaylistMoveTranslatesSwiftUIInsertionOffsets() {
        XCTAssertEqual(playlistMoveTarget(from: 0, destination: 4, count: 4), 3)
        XCTAssertEqual(playlistMoveTarget(from: 3, destination: 0, count: 4), 0)
        XCTAssertNil(playlistMoveTarget(from: 2, destination: 3, count: 4))
        XCTAssertNil(playlistMoveTarget(from: 3, destination: 5, count: 4))
    }
}
