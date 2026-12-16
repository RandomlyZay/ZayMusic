import Foundation
import XCTest
@testable import ZayMusic

final class SearchLogicTests: XCTestCase {
    func testPreviewWarmIDsAreBoundedDistinctAndSkipLibraryAndNonSongs() {
        let rows: [[String: Any]] = [["id": "saved"], ["id": "yt:first"], ["id": "yt:first"],
                                     ["id": "yt:"], ["id": "yt:album", "browseKind": "albums"],
                                     ["id": "yt:second"], ["id": "yt:third"]]
        XCTAssertEqual(previewWarmIDs(rows), ["yt:first", "yt:second"],
                       "At most two distinct yt: songs, in row order")
        XCTAssertEqual(previewWarmIDs([["id": "saved"], ["id": "yt:album", "browseKind": "albums"]]), [],
                       "Library songs and non-song rows are never warmed")
        XCTAssertEqual(previewWarmIDs([[String: Any]]()), [])
        var visited = 0
        let lazyRows = rows.lazy.map { row in visited += 1; return row }
        XCTAssertEqual(previewWarmIDs(lazyRows), ["yt:first", "yt:second"])
        XCTAssertEqual(visited, rows.count - 1)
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
    func testLateMixedOrderOnlyRetriesOnceAndDoesNotDisplaceASavedArtist() throws {
        let partial: [String: Any] = ["extra": ["searchOrderPending": true],
                                     "rows": [["id": "yt:one", "title": "One"]]]
        let artist: [String: Any] = ["id": "ytartist:artist", "name": "Artist",
                                     "browseKind": "artists", "searchRank": 0]
        let ranked: [String: Any] = ["rows": [artist, ["id": "yt:one", "title": "One", "searchRank": 1]]]
        for savedFirst in [true, false] {
            var progress = SearchProgress()
            if savedFirst { XCTAssertTrue(progress.receiveCached(ranked)) }
            progress.receive(partial, local: false)
            XCTAssertTrue(progress.orderPending)
            let visible = try XCTUnwrap(progress.snapshot(query: "Artist")["rows"] as? [[String: Any]])
            XCTAssertEqual(visible.first?["id"] as? String, savedFirst ? "ytartist:artist" : "yt:one")
            if !savedFirst { XCTAssertTrue(progress.receiveCached(ranked)) }
            progress.receive(["rows": [["id": "local", "title": "Saved track"]]], local: true)
            let finished = try XCTUnwrap(progress.finishOrder(query: "Artist") { encodeJSON(ranked) })
            let rows = try XCTUnwrap(finished["rows"] as? [[String: Any]])
            XCTAssertEqual(rows.compactMap { $0["id"] as? String }, ["ytartist:artist", "yt:one", "local"])
            XCTAssertNil(progress.finishOrder(query: "Artist") { XCTFail("Repeated a finished query"); return nil })
        }
        var stalled = SearchProgress()
        stalled.receive(partial, local: false)
        XCTAssertNil(stalled.finishOrder(query: "Artist") { encodeJSON(partial) })
        XCTAssertNil(stalled.finishOrder(query: "Artist") { XCTFail("Repeated a stalled lookup"); return nil })
        XCTAssertEqual((stalled.online?["rows"] as? [[String: Any]])?.first?["id"] as? String, "yt:one")
    }

    func testCachedOrderAppearsFirstAndNeverReplacesNewerResults() throws {
        let cached: [String: Any] = ["rows": [["id": "yt:old", "title": "Old"]]]
        var progress = SearchProgress()
        XCTAssertFalse(progress.receiveCached([:]))
        XCTAssertTrue(progress.receiveCached(cached))
        let rows = try XCTUnwrap(progress.snapshot(query: "Old")["rows"] as? [[String: Any]])
        XCTAssertEqual(rows.first?["id"] as? String, "yt:old")
        progress.receive(["rows": [[String: Any]]()], local: false)
        XCTAssertFalse(progress.receiveCached(cached))
        XCTAssertTrue(try XCTUnwrap(progress.snapshot(query: "Old")["rows"] as? [[String: Any]]).isEmpty)
    }

    func testRefreshingAfterASaveKeepsCachedRanksAndReplacesTheRecording() throws {
        var reads = 0
        let library = { () -> String? in
            reads += 1
            return encodeJSON(["rows": [["id": "local", "title": "Love", "artist": "Musiq", "duration": 304]]])
        }
        XCTAssertNil(SearchProgress.refreshLibrary(query: "Musiq", cached: "null", library: library))
        XCTAssertEqual(reads, 0)
        let cached = encodeJSON(["rows": [
            ["id": "ytartist:one", "title": "Musiq", "browseKind": "artists", "searchRank": 0],
            ["id": "yt:a", "title": "Love", "artist": "Musiq", "duration": 304, "searchRank": 1],
            ["id": "record", "title": "Album", "browseKind": "newAlbums", "searchRank": 2]
        ], "extra": ["correction": "Musiq Soulchild"]])
        let merged = try XCTUnwrap(SearchProgress.refreshLibrary(query: "Musiq", cached: cached, library: library))
        XCTAssertEqual(reads, 1)
        let rows = try XCTUnwrap(merged["rows"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["id"] as? String }, ["ytartist:one", "local", "record"])
        XCTAssertEqual((merged["extra"] as? [String: Any])?["correction"] as? String, "Musiq Soulchild")
    }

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

    func testSavedAlbumSongStaysDistinctFromADifferentUpload() throws {
        let albumID = "album123456"
        let videoID = "video123456"
        let saved: [String: Any] = ["id": "saved", "title": "Huis Clos", "artist": "MEMODEMO",
                                    "duration": 199, "sourceVideoId": albumID, "suffix": "m4a"]
        let local: [String: Any] = ["rows": [saved]]
        var video: [String: Any] = ["id": "yt:\(videoID)", "title": "Huis Clos", "artist": "MEMODEMO",
                                    "duration": 200, "searchRank": 0]
        var album: [String: Any] = ["id": "yt:\(albumID)", "title": "Huis Clos", "artist": "MEMODEMO",
                                    "duration": 200, "searchRank": 1]
        for localFirst in [true, false] {
            let online: [String: Any] = ["rows": [video, album]]
            var progress = SearchProgress()
            progress.receive(localFirst ? local : online, local: localFirst)
            progress.receive(localFirst ? online : local, local: !localFirst)
            let rows = try XCTUnwrap(progress.snapshot(query: "Huis Clos MEMODEMO")["rows"] as? [[String: Any]])
            XCTAssertEqual(rows.compactMap { $0["id"] as? String }, ["yt:\(videoID)", "saved"])
            XCTAssertEqual(rows.last?["sourceVideoId"] as? String, albumID)
            XCTAssertEqual(rows.last?["suffix"] as? String, "m4a")
        }
        video["searchRank"] = 1
        album["searchRank"] = 0
        let swapped = musicResults([saved, video, album], query: "Huis Clos MEMODEMO").rows
        XCTAssertEqual(swapped.compactMap { $0["id"] as? String }, ["saved", "yt:\(videoID)"])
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

    func testMixedRankingSurvivesTheMergeAndEachFilter() throws {
        let local: [String: Any] = ["rows": [
            ["id": "saved", "title": "Around the World", "artist": "Daft Punk", "duration": 429],
            ["id": "another", "title": "Daft Punk", "artist": "Pentatonix"]
        ]]
        let online: [String: Any] = ["rows": [
            ["id": "yt:other", "title": "One More Time", "artist": "Daft Punk", "searchRank": 3],
            ["id": "yt:match", "title": "Around the World", "artist": "Daft Punk", "duration": 430, "searchRank": 1],
            ["id": "yt:extra", "title": "Something About Us", "artist": "Daft Punk"],
            ["id": "release", "title": "Discovery", "browseKind": "newAlbums", "searchRank": 2],
            ["id": "ytartist:duo", "title": "Daft Punk", "browseKind": "artists", "searchRank": 0]
        ]]
        for localFirst in [true, false] {
            var progress = SearchProgress()
            progress.receive(localFirst ? local : online, local: localFirst)
            progress.receive(localFirst ? online : local, local: !localFirst)
            let value = progress.snapshot(query: "Daft Punk")
            let rows = try XCTUnwrap(value["rows"] as? [[String: Any]])
            let sections = try XCTUnwrap((value["extra"] as? [String: Any])?["sections"] as? [[String: Any]])
            let expected = ["ytartist:duo", "saved", "release", "yt:other", "another", "yt:extra"]
            XCTAssertEqual(rows.compactMap { $0["id"] as? String }, expected)
            XCTAssertEqual(previewWarmIDs(rows), ["yt:other", "yt:extra"])
            for (chip, ids) in [("all", expected), ("songs", ["saved", "yt:other", "another", "yt:extra"]),
                                ("albums", ["release"]), ("artists", ["ytartist:duo"]), ("library", ["saved", "another"])] {
                let shown = filterSearch(rows, sections: sections, filter: chip)
                let groups = searchSections(shown.sections, rowCount: shown.rows.count, highlightFirst: true)
                XCTAssertEqual(groups.flatMap(\.range), Array(shown.rows.indices), chip)
                XCTAssertEqual(shown.rows.compactMap { $0["id"] as? String }, ids, chip)
            }
        }
    }

    func testProviderDecidesBetweenATitleTrackAndItsAlbum() {
        for albumFirst in [true, false] {
            let rows: [[String: Any]] = [
                ["id": "yt:track", "title": "Views", "artist": "Drake", "searchRank": albumFirst ? 1 : 0],
                ["id": "album", "title": "Views", "artist": "Drake", "browseKind": "newAlbums",
                 "pinned": true, "searchRank": albumFirst ? 0 : 1]
            ]
            let result = musicResults(rows, query: "Drake Views")
            XCTAssertEqual(result.rows.compactMap { $0["id"] as? String },
                           albumFirst ? ["album", "yt:track"] : ["yt:track", "album"])
        }
    }

    func testLibraryAndOlderServersCanFeatureCollectionsWithoutRanks() {
        let rows: [[String: Any]] = [
            ["id": "song", "title": "One More Time", "artist": "Daft Punk"],
            ["id": "album", "title": "Discovery", "artist": "Daft Punk", "browseKind": "albums"],
            ["id": "artist", "name": "Daft Punk", "browseKind": "artists"]
        ]
        for (query, best) in [("daft pu", "artist"), ("daft punk", "artist"),
                              ("Discovery Daft Punk", "album"), ("One More Time", "song")] {
            XCTAssertEqual(musicResults(rows, query: query).rows.first?["id"] as? String, best)
        }
        let pinned: [String: Any] = ["id": "pinned", "title": "Discovery", "browseKind": "newAlbums", "pinned": true]
        XCTAssertEqual(musicResults(rows + [pinned], query: "Daft Punk Discovery").rows.first?["id"] as? String, "pinned")
    }

    func testFollowedArtistAppearsOnceAtItsOnlineRank() {
        let rows: [[String: Any]] = [
            ["id": "ytartist:one", "name": "A", "browseKind": "artists", "starred": "saved"],
            ["id": "yt:track", "title": "A", "searchRank": 1],
            ["id": "ytartist:one", "title": "A", "browseKind": "artists", "searchRank": 0],
            ["id": "ytartist:two", "title": "A", "browseKind": "artists", "searchRank": 2]
        ]
        let result = musicResults(rows, query: "A")
        XCTAssertEqual(result.rows.compactMap { $0["id"] as? String }, ["ytartist:one", "yt:track", "ytartist:two"])
        XCTAssertEqual(result.rows.first?["starred"] as? String, "saved")
    }

    func testOfflineSearchKeepsLibraryMatchesWhenOnlineSearchIsUnavailable() throws {
        var progress = SearchProgress()
        progress.receive(["offline": true, "rows": [
            ["id": "song", "title": "The Sweet Escape", "artist": "Gwen Stefani"],
            ["id": "album", "title": "Love. Angel. Music. Baby.", "browseKind": "albums"]
        ]], local: true)
        let snapshot = progress.snapshot(query: "love angel music baby")
        let rows = try XCTUnwrap(snapshot["rows"] as? [[String: Any]])
        XCTAssertEqual(snapshot["offline"] as? Bool, true)
        XCTAssertEqual(rows.first?["id"] as? String, "album")
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(musicResults([], query: "missing").sections.isEmpty)
    }
}

extension SearchLogicTests {
    func testTrackDetailsUseTheReportedSourceEvenWithIdenticalMetadata() {
        var song: [String: Any] = ["id": "yt:stream", "title": "Huis Clos", "artist": " MEMODEMO ",
                                   "album": "METRO JAMMERS", "duration": 200.0]
        song["candidate"] = ["source": "youtube"]
        let video = SearchTrackDetails(song: song)
        XCTAssertEqual(video.summary, "YouTube video · 3:20")
        XCTAssertEqual(video.credits, "MEMODEMO · METRO JAMMERS")
        song["candidate"] = ["source": "ytmusic", "explicit": true]
        let track = SearchTrackDetails(song: song)
        XCTAssertEqual(track.summary, "YouTube Music song · 3:20")
        XCTAssertTrue(track.explicit)
        XCTAssertEqual(track.accessibilityLabel(title: "Huis Clos"),
                       "Huis Clos, YouTube Music song, MEMODEMO · METRO JAMMERS, Explicit, 3:20")
        song["id"] = "saved"
        XCTAssertEqual(SearchTrackDetails(song: song).summary, "Library song · 3:20")
    }

    func testTrackDetailsOmitUnknownValuesWithoutInferringTheSource() {
        let sparse = SearchTrackDetails(song: ["id": "yt:old", "artist": "  ", "album": NSNull(),
                                               "title": "Official Video", "duration": 0])
        XCTAssertEqual(sparse.credits, "")
        XCTAssertEqual(sparse.summary, "Song")
        XCTAssertEqual(sparse.accessibilityLabel(title: "Official Video"), "Official Video, Song")
        XCTAssertFalse(sparse.explicit)
        let saved = SearchTrackDetails(song: ["id": "local", "artist": "Singer", "album": "",
                                              "duration": Double.infinity, "explicitStatus": "explicit"])
        XCTAssertEqual(saved.credits, "Singer")
        XCTAssertEqual(saved.summary, "Library song")
        XCTAssertTrue(saved.explicit)
    }

    func testMixedHitsHaveTheirOwnHeadingAfterTheTopResult() {
        let sections: [[String: Any]] = [["title": "", "start": 0, "count": 3],
                                        ["title": "Songs", "start": 3, "count": 1]]
        let groups = searchSections(sections, rowCount: 4, highlightFirst: true)
        XCTAssertEqual(groups.map(\.title), ["Top result", "More results", "Songs"])
        XCTAssertEqual(groups.map(\.range), [0..<1, 1..<3, 3..<4])
        XCTAssertEqual(searchSections([], rowCount: 2, highlightFirst: false).map(\.title), [""])
    }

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
