import Foundation
import XCTest
@testable import ZayMusic

final class SearchLogicTests: XCTestCase {
    func testOnlyFirstPreviewNeedsPreparation() {
        XCTAssertNil(firstPreviewID([["id": "saved"]]))
        XCTAssertEqual(firstPreviewID([["id": "saved"], ["id": "yt:first"], ["id": "yt:next"]]), "yt:first")
    }

    func testPreviewWarmIDsAreBoundedDistinctAndSkipLibraryAndNonSongs() {
        let rows: [[String: Any]] = [["id": "saved"], ["id": "yt:first"], ["id": "yt:first"],
                                     ["id": "yt:"], ["id": "yt:album", "browseKind": "albums"],
                                     ["id": "yt:second"], ["id": "yt:third"]]
        XCTAssertEqual(previewWarmIDs(rows), ["yt:first", "yt:second"],
                       "At most two distinct yt: songs, in row order")
        XCTAssertEqual(previewWarmIDs(rows, limit: 1), ["yt:first"])
        XCTAssertEqual(previewWarmIDs(rows, limit: 0), [])
        XCTAssertEqual(previewWarmIDs([["id": "saved"], ["id": "yt:album", "browseKind": "albums"]]), [],
                       "Library songs and non-song rows are never warmed")
        XCTAssertEqual(previewWarmIDs([[String: Any]]()), [])
        XCTAssertEqual(previewWarmIDs(["saved", "yt:a", "yt:a", "yt:", "yt:b", "yt:c"]), ["yt:a", "yt:b"],
                       "The raw-ID form dedupes and caps the same way")
    }

    func testRecentSearchesKeepTheNewestTen() {
        var searches = RecentSearches()
        for index in 1...12 { searches.record("query \(index)") }
        XCTAssertEqual(searches.terms.count, RecentSearches.limit)
        XCTAssertEqual(searches.terms.first, "query 12")
        XCTAssertEqual(searches.terms.last, "query 3")
    }

    func testRepeatingASearchMovesItToTheFrontWithoutADuplicate() {
        var searches = RecentSearches()
        searches.record("Daft Punk")
        searches.record("Boards of Canada")
        searches.record("  daft punk ")
        XCTAssertEqual(searches.terms, ["daft punk", "Boards of Canada"], "The newest spelling wins")
    }

    func testRecentSearchesSkipBlanksLinksAndOverlongText() {
        var searches = RecentSearches()
        searches.record("   ")
        searches.record("\n\t")
        searches.record("https://www.youtube.com/watch?v=abc123")
        searches.record("youtu.be/abc123")
        searches.record(String(repeating: "a", count: RecentSearches.maximumLength + 1))
        XCTAssertTrue(searches.isEmpty, "Nothing worth repeating is stored")
        searches.record(String(repeating: "a", count: RecentSearches.maximumLength))
        XCTAssertEqual(searches.terms.count, 1, "The limit itself is allowed")
    }

    func testRemoveAndClear() {
        var searches = RecentSearches(["One", "Two"])
        searches.remove("one")
        XCTAssertEqual(searches.terms, ["Two"])
        searches.clear()
        XCTAssertTrue(searches.isEmpty)
    }

    func testStoredSearchesRoundTripAndDiscardJunk() throws {
        let suite = "recent-search-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["  Daft Punk ", "", "https://youtu.be/x", "Aphex Twin", " daft punk "],
                     forKey: RecentSearchStore.key)
        let loaded = RecentSearchStore.load(defaults)
        XCTAssertEqual(loaded.terms, ["Daft Punk", "Aphex Twin"], "Stored junk is dropped and repeats collapse")
        RecentSearchStore.save(loaded, to: defaults)
        XCTAssertEqual(RecentSearchStore.load(defaults), loaded, "Reading never reorders what was saved")
    }

    func testSearchChipsChooseTheCorePageThatAnswersThem() {
        XCTAssertEqual(SearchChip.all.page, "Omnibar")
        XCTAssertEqual(SearchChip.songs.page, "Omnibar")
        XCTAssertEqual(SearchChip.albums.page, "Omnibar")
        XCTAssertEqual(SearchChip.artists.page, "Omnibar")
        XCTAssertEqual(SearchChip.library.page, "Search", "In my library is the library-only page")
        XCTAssertEqual(SearchChip.youtube.page, "New music", "From YouTube is the fetch-only page")
        XCTAssertEqual(SearchChip.allCases.filter(\.narrowsResults).map(\.rawValue), ["songs", "albums", "artists"])
    }

    func testArtistsChipKeepsOnlyArtists() {
        let rows: [[String: Any]] = [["id": "s1"], ["id": "al", "browseKind": "albums"], ["id": "ar", "browseKind": "artists"],
                                     ["id": "yt:v"], ["id": "na", "browseKind": "newAlbums"]]
        let sections: [[String: Any]] = [["title": "In your library", "start": 0, "count": 1], ["title": "Albums", "start": 1, "count": 1],
                                         ["title": "Artists", "start": 2, "count": 1], ["title": "New music", "start": 3, "count": 1],
                                         ["title": "New albums", "start": 4, "count": 1]]
        let shown = filterSearch(rows, sections: sections, filter: SearchChip.artists.rawValue)
        XCTAssertEqual(shown.rows.compactMap { $0["id"] as? String }, ["ar"])
        XCTAssertEqual(shown.sections.compactMap { $0["title"] as? String }, ["Artists"])
        XCTAssertEqual(shown.sections.compactMap { $0["start"] as? Int }, [0], "Filtered sections index the filtered rows")
    }

    func testYouTubeLinksAreResolvedInsteadOfSearched() {
        for link in ["https://www.youtube.com/watch?v=abc123", "youtu.be/abc123", "youtube.com/shorts/xyz",
                     "https://music.youtube.com/playlist?list=PL1", "https://www.youtube.com/playlist?list=PL2",
                     "https://music.youtube.com/browse/MPRE1", " youtube.com/watch?v=abc "] {
            XCTAssertTrue(isYouTubeLink(link), link)
        }
        for text in ["", "   ", "Daft Punk", "youtube.com/feed/trending", "https://www.youtube.com/watch?v=",
                     "https://example.invalid/watch?v=abc", "https://www.youtube.com", "mailto:someone@example.invalid"] {
            XCTAssertFalse(isYouTubeLink(text), text)
        }
    }
}

extension SearchLogicTests {
    func testProgressiveSearchPublishesEitherSourceAndAlwaysPrefersSavedRecording() throws {
        let local: [String: Any] = ["rows": [["id": "saved", "title": "Love", "artist": "Musiq", "duration": 304]]]
        let remote: [String: Any] = [
            "rows": [["id": "yt:match", "title": "Love", "artist": "Musiq", "duration": 304],
                     ["id": "yt:live", "title": "Love (Live)", "artist": "Musiq", "duration": 346]],
            "extra": ["correction": "Love Musiq"]
        ]
        for localFirst in [true, false] {
            var progress = SearchProgress()
            progress.receive(localFirst ? local : remote, local: localFirst)
            let initial = try XCTUnwrap(progress.snapshot(query: "Love")["rows"] as? [[String: Any]])
            XCTAssertEqual(initial.compactMap { $0["id"] as? String }, localFirst ? ["saved"] : ["yt:match", "yt:live"])
            progress.receive(localFirst ? remote : local, local: !localFirst)
            let merged = try XCTUnwrap(progress.snapshot(query: "Love")["rows"] as? [[String: Any]])
            XCTAssertEqual(merged.compactMap { $0["id"] as? String }, ["saved", "yt:live"])
            XCTAssertEqual((progress.snapshot(query: "Love")["extra"] as? [String: Any])?["correction"] as? String, "Love Musiq")
        }
    }

    func testUnifiedResultsPreferExactSongsAndKeepDifferentVersions() {
        let rows: [[String: Any]] = [
            ["id": "library", "title": "Love (Live)", "artist": "Musiq Soulchild", "duration": 303],
            ["id": "al", "title": "Love", "browseKind": "albums"],
            ["id": "yt:studio", "title": "Love", "artist": "Musiq Soulchild", "duration": 305],
            ["id": "yt:live", "title": "Love (Live)", "artist": "Musiq Soulchild", "duration": 304],
            ["id": "yt:other", "title": "Love (Live)", "artist": "Musiq Soulchild", "duration": 240]
        ]
        let output = musicResults(rows, query: "love musiq soulchild")
        XCTAssertEqual(output.rows.compactMap { $0["id"] as? String }, ["yt:studio", "library", "yt:other", "al"])
        XCTAssertEqual(output.sections.compactMap { $0["start"] as? Int }, [0, 3])
    }
}

extension SearchLogicTests {
    func testTopResultKeepsIndicesAndDoesNotDuplicateSmallGroups() {
        let sections: [[String: Any]] = [["title": "Songs", "start": 0, "count": 1],
                                        ["title": "Albums", "start": 1, "count": 2]]
        let groups = searchSections(sections, rowCount: 3, highlightFirst: true)
        XCTAssertEqual(groups.map(\.title), ["Top result", "Albums"])
        XCTAssertEqual(groups.flatMap(\.range), [0, 1, 2])
        XCTAssertEqual(searchSections([], rowCount: 1, highlightFirst: true).map(\.range), [0..<1])
        XCTAssertEqual(searchSections([], rowCount: 3, highlightFirst: false).map(\.range), [0..<3])
        XCTAssertFalse(searchSections([], rowCount: 0, highlightFirst: true).contains { $0.title == "Top result" })
    }
}
