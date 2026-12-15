import XCTest
@testable import ZayMusic

final class ArtistRadioTests: XCTestCase {
    private let context: [String: Any] = ["kind": "artists", "id": "artist-1", "name": "Artist"]

    private func songs(_ count: Int) -> [[String: Any]] {
        (0..<count).map { ["id": "song-\($0)", "title": "Song \($0)"] }
    }

    func testRadioCanStartWhilePopularIsStillLoading() {
        let early = artistRadioRequest(.artistRadio, context: context, title: "Artist", popular: [], fallback: [])
        XCTAssertEqual(early?.selection["op"] as? String, "artistRadio")
        XCTAssertEqual(early?.waitingForStation, true)
        XCTAssertNil(artistRadioRequest(.artistRadio, context: ["id": ""], title: "Artist", popular: songs(1), fallback: []))
        let loaded = artistRadioRequest(.artistRadio, context: context, title: "Artist", popular: [], fallback: songs(3))
        XCTAssertEqual(loaded?.waitingForStation, false)
        let seeds = loaded?.selection["songs"] as? [[String: Any]] ?? []
        XCTAssertEqual(seeds.compactMap { $0["id"] as? String }, ["song-0", "song-1", "song-2"])
    }

    func testRadioRequestCapsPopularSongsInOrderAndIgnoresNonSongs() {
        var rows = songs(15)
        rows.insert(["id": "album", "browseKind": "albums"], at: 0)
        let request = artistRadioRequest(.artistRadio, context: context, title: "Artist",
                                         popular: rows, fallback: songs(4))
        XCTAssertEqual(request?.selection["op"] as? String, "artistRadio")
        let sent = request?.selection["songs"] as? [[String: Any]] ?? []
        XCTAssertEqual(sent.count, 10)
        XCTAssertEqual(sent.compactMap { $0["id"] as? String }, (0..<10).map { "song-\($0)" })
        XCTAssertEqual(request?.failure, "Couldn’t start artist radio.")
    }

    func testRadioUsesCollectionTracksOnlyWhenPopularIsEmpty() {
        let fallback = songs(12)
        let empty = artistRadioRequest(.artistRadio, context: context, title: "Artist", popular: [], fallback: fallback)
        XCTAssertEqual((empty?.selection["songs"] as? [[String: Any]] ?? []).count, 10)
        let mixed = artistRadioRequest(.artistRadio, context: context, title: "Artist",
                                       popular: [["id": "not-a-song", "browseKind": "albums"]], fallback: fallback)
        XCTAssertEqual((mixed?.selection["songs"] as? [[String: Any]])?.first?["id"] as? String, "song-0")
    }

    func testLibraryShuffleNeedsOnlyAValidContext() {
        let request = artistRadioRequest(.libraryShuffle, context: context, title: "Artist", popular: [], fallback: [])
        XCTAssertEqual(request?.selection["op"] as? String, "artistLibraryShuffle")
        XCTAssertNil(request?.selection["songs"])
        XCTAssertEqual(request?.failure, "Couldn’t shuffle your library.")
        XCTAssertNil(artistRadioRequest(.libraryShuffle, context: ["kind": "artists"], title: "Artist",
                                        popular: songs(2), fallback: []))
    }

    func testContextIsNormalizedForArtistPlayback() {
        let raw: [String: Any] = ["browseId": "UCartist", "name": "  Real Artist  "]
        let request = artistRadioRequest(.libraryShuffle, context: raw, title: "Fallback",
                                         popular: [], fallback: [])
        XCTAssertEqual(request?.context["kind"] as? String, "artists")
        XCTAssertEqual(request?.context["id"] as? String, "ytartist:UCartist")
        XCTAssertEqual(request?.context["name"] as? String, "Real Artist")

        let named = artistRadioContext(["id": "local-artist"], title: "Page Title")
        XCTAssertEqual(named?["kind"] as? String, "artists")
        XCTAssertEqual(named?["name"] as? String, "Page Title")
        XCTAssertNil(artistRadioContext(["id": "   "], title: "Page Title"))
    }

    func testChoiceTitlesIconsAndAccessibilityLabels() {
        XCTAssertEqual(ArtistRadioAction.artistRadio.title, "Artist Radio")
        XCTAssertEqual(ArtistRadioAction.artistRadio.systemImage, "dot.radiowaves.left.and.right")
        XCTAssertEqual(ArtistRadioAction.libraryShuffle.title, "Shuffle My Library")
        XCTAssertEqual(ArtistRadioAction.libraryShuffle.systemImage, "shuffle")
        XCTAssertEqual(ArtistRadioAction.artistRadio.accessibilityLabel(artist: "Miles"),
                       "Artist Radio for Miles")
        XCTAssertEqual(ArtistRadioAction.libraryShuffle.accessibilityLabel(artist: "Miles"),
                       "Shuffle My Library for Miles")
    }

    func testArtistSessionsAreSeparateFromAutoplayAndLinkBackToTheArtist() {
        let radio = ["id": "artist", "kind": "artists", "name": "Waves", "artistMode": "radio"]
        let library = ["id": "artist", "kind": "artists", "name": "Waves", "artistMode": "libraryShuffle"]
        for enabled in [true, false] {
            XCTAssertTrue(ArtistRadioAction.canExtend(radio, autoplay: enabled))
            XCTAssertFalse(ArtistRadioAction.canExtend(library, autoplay: enabled))
            XCTAssertEqual(ArtistRadioAction.canExtend(context, autoplay: enabled), enabled)
        }
        XCTAssertNil(ArtistRadioAction(context: ["kind": "albums", "artistMode": "radio"]))
        XCTAssertEqual(playerHeaderText(context: radio, viaRadio: true),
                       PlayerHeaderText(caption: "PLAYING FROM ARTIST RADIO", title: "Waves", collectionKind: "artists"))
        XCTAssertEqual(playerHeaderText(context: library, viaRadio: false),
                       PlayerHeaderText(caption: "PLAYING FROM YOUR LIBRARY", title: "Waves", collectionKind: "artists"))
        XCTAssertEqual(queueSourceTitle(radio), "From Waves Radio")
        XCTAssertEqual(queueSourceTitle(library), "Your songs by Waves")
        XCTAssertEqual(queueSourceTitle([:]), "Next up")
        XCTAssertEqual(queueSourceTitle(context), "From Artist")
    }

    func testBadSeedRowsNeverEnterTheQueue() {
        let seeds: [[String: Any]] = [[:], ["id": "  "], ["id": "album", "browseKind": "albums"]]
        let early = artistRadioRequest(.artistRadio, context: context, title: "Artist", popular: seeds, fallback: [])
        XCTAssertEqual(early?.waitingForStation, true)
        XCTAssertEqual((early?.selection["songs"] as? [[String: Any]])?.count, 0)
        XCTAssertNil(artistRadioContext(["id": "artist"], title: " "))
    }
}
