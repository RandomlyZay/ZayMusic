import XCTest
@testable import ZayMusic

final class PlaylistSheetLogicTests: XCTestCase {
    private func encoded(_ rows: [[String: Any]]) -> String {
        encodeJSON(rows, sorted: true)
    }

    private func referenceUniqueSongs(_ songs: [[String: Any]]) -> [[String: Any]] {
        var seen: Set<String> = []
        return playableRows(songs).filter { row in
            guard let id = row["id"] as? String, !id.isEmpty else { return false }
            return seen.insert(id).inserted
        }
    }

    private func referenceApplying(_ resolved: [String: String], to songs: [[String: Any]]) -> [[String: Any]] {
        referenceUniqueSongs(songs.map { song in
            guard let key = song["id"] as? String, let id = resolved[key] else { return song }
            var resolvedSong = song
            resolvedSong["id"] = id
            return resolvedSong
        })
    }

    private func referenceOrdered(_ rows: [[String: Any]], recent: [String]) -> [[String: Any]] {
        rows.filter { !isListenSource($0) }.enumerated().sorted { first, second in
            let a = recent.firstIndex(of: first.element["id"] as? String ?? "") ?? Int.max
            let b = recent.firstIndex(of: second.element["id"] as? String ?? "") ?? Int.max
            return a == b ? first.offset < second.offset : a < b
        }.map(\.element)
    }

    private final class CountingSequence: Sequence {
        let values: [String]
        private(set) var visited = 0

        init(_ values: [String]) { self.values = values }

        func makeIterator() -> AnyIterator<String> {
            var index = 0
            return AnyIterator { [self] in
                guard index < values.count else { return nil }
                let value = values[index]
                index += 1
                visited += 1
                return value
            }
        }
    }

    func testSourceDeduplicatesPlayableSongsAndSortsStableKey() {
        let source = PlaylistSheetSource([
            ["id": "b", "title": "B", "browseKind": "songs"],
            ["id": "a", "title": "A"],
            ["id": "b", "title": "B duplicate"],
            ["id": "", "title": "Empty"],
            ["title": "Missing"],
            ["id": "c", "title": "C", "browseKind": "artists"],
            ["id": "a", "title": "A duplicate"],
        ])
        XCTAssertEqual(source.selectionKey, ["a", "b"])
        XCTAssertEqual(source.songs.compactMap { $0["id"] as? String }, ["b", "a"])
        XCTAssertEqual(source.songs.compactMap { $0["title"] as? String }, ["B", "A"])
    }

    func testApplyingMatchesReferenceAcrossResolutionCollisionsAndInvalidRows() {
        let songs: [[String: Any]] = [
            ["id": "yt:a", "title": "Preview A"],
            ["id": "yt:b", "title": "Preview B"],
            ["id": "lib1", "title": "Already library"],
            ["id": "yt:c", "title": "Empty resolution"],
            ["id": "yt:d", "title": "Preview D"],
            ["title": "Missing ID"],
            ["id": "", "title": "Empty ID"],
            ["id": "non-song", "browseKind": "artists"],
        ]
        let resolved = ["yt:a": "lib1", "yt:b": "lib1", "yt:c": "", "yt:d": "lib2"]
        let expected = referenceApplying(resolved, to: songs)
        let actual = PlaylistSheetLogic.applying(resolved, to: songs)
        XCTAssertEqual(encoded(actual), encoded(expected))
        XCTAssertEqual(actual.compactMap { $0["id"] as? String }, ["lib1", "lib2"])
        XCTAssertEqual(actual.compactMap { $0["title"] as? String }, ["Preview A", "Preview D"])
        XCTAssertEqual(encoded(PlaylistSheetLogic.applying([:], to: songs)), encoded(referenceApplying([:], to: songs)))
        XCTAssertFalse(PlaylistSheetLogic.hasPreviews(actual))
        XCTAssertTrue(PlaylistSheetLogic.hasPreviews([["id": "yt:a"], ["id": "lib2"]]))
        XCTAssertFalse(PlaylistSheetLogic.hasPreviews([["id": "lib1"], ["id": "lib2"]]))
    }

    func testOrderingMatchesNaiveRecentLookupAndStableTies() {
        let rows: [[String: Any]] = [
            ["id": "unknown", "name": "Unknown"],
            ["id": "p2", "name": "Second"],
            ["id": "Listen (M)", "name": "Listen (M)"],
            ["id": "p1", "name": "First"],
            ["id": "p2", "name": "Second again"],
            ["name": "No ID"],
            ["id": "p3", "name": "Third"],
        ]
        let recent = ["p1", "p1", "p3"]
        let expected = referenceOrdered(rows, recent: recent)
        let actual = PlaylistSheetLogic.ordered(rows, recent: recent)
        XCTAssertEqual(encoded(actual), encoded(expected))
        XCTAssertEqual(actual.compactMap { $0["name"] as? String },
                       ["First", "Third", "Unknown", "Second", "Second again", "No ID"])
    }

    func testOrderingMatchesReferenceOnLargeInputAndScansRecentIDsOnce() {
        let rows: [[String: Any]] = (0..<220).map { index in
            ["id": "p\(index % 70)", "name": "\(index)"]
        }
        let recent = (0..<180).map { "p\((($0 * 37) % 90))" }
        let sequence = CountingSequence(recent)
        let actual = PlaylistSheetLogic.ordered(rows, recent: sequence)
        XCTAssertEqual(encoded(actual), encoded(referenceOrdered(rows, recent: recent)))
        XCTAssertEqual(sequence.visited, recent.count)
        XCTAssertEqual(PlaylistSheetLogic.ordered(rows, recent: []).compactMap { $0["name"] as? String },
                       rows.compactMap { $0["name"] as? String })
    }
}
