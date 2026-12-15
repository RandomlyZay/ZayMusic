import XCTest
@testable import ZayMusic

final class SongRadioTests: XCTestCase {
    func testRequestKeepsExactSavedSeedAndBuildsSongRadioContext() {
        let song: [String: Any] = [
            "id": "saved-1",
            "title": "  Seed Song  ",
            "artist": "Seed Artist",
            "album": "Seed Album",
            "duration": 231.5,
            "starred": "2026-01-01T00:00:00Z",
            "coverArt": "cover-1",
        ]
        let request = songRadioRequest(song)
        XCTAssertEqual(request?.context["kind"] as? String, "songRadio")
        XCTAssertEqual(request?.context["id"] as? String, "saved-1")
        XCTAssertEqual(request?.context["name"] as? String, "Seed Song")
        XCTAssertEqual(request?.context["artist"] as? String, "Seed Artist")
        XCTAssertEqual(request?.selection["op"] as? String, "songRadio")
        let seeds = request?.selection["songs"] as? [[String: Any]] ?? []
        XCTAssertEqual(seeds.count, 1)
        XCTAssertEqual(seeds.first?["id"] as? String, "saved-1")
        XCTAssertEqual(seeds.first?["title"] as? String, "  Seed Song  ")
        XCTAssertEqual(seeds.first?["artist"] as? String, "Seed Artist")
        XCTAssertEqual(seeds.first?["album"] as? String, "Seed Album")
        XCTAssertEqual(seeds.first?["duration"] as? Double, 231.5)
        XCTAssertEqual(seeds.first?["starred"] as? String, "2026-01-01T00:00:00Z")
        XCTAssertEqual(seeds.first?["coverArt"] as? String, "cover-1")
    }

    func testRequestAcceptsStreamingSongAndStripsQueueBookkeeping() {
        let song: [String: Any] = [
            "id": "yt:abc123_4-56",
            "browseKind": "songs",
            "title": "Stream",
            "artist": "Artist",
            "viaRadio": true,
            "autoplay": true,
            "queueLane": "radio",
            "queueIndex": 4,
            "playlistId": "label",
            "playlistIndex": 9,
        ]
        let request = songRadioRequest(song)
        XCTAssertEqual(request?.context["id"] as? String, "yt:abc123_4-56")
        XCTAssertEqual(request?.context["name"] as? String, "Stream")
        let seeds = request?.selection["songs"] as? [[String: Any]] ?? []
        XCTAssertEqual(seeds.count, 1)
        let seed = seeds.first ?? [:]
        XCTAssertEqual(seed["id"] as? String, "yt:abc123_4-56")
        XCTAssertEqual(seed["browseKind"] as? String, "songs")
        for key in ["viaRadio", "autoplay", "queueLane", "queueIndex", "playlistId", "playlistIndex"] {
            XCTAssertNil(seed[key], "\(key) should not travel with the seed")
        }
    }

    func testRequestFallsBackForMissingTitleAndEmptyArtist() {
        let request = songRadioRequest(["id": "saved-2", "title": "   "])
        XCTAssertEqual(request?.context["name"] as? String, "Untitled")
        XCTAssertEqual(request?.context["artist"] as? String, "")
        let missing = songRadioRequest(["id": "saved-3"])
        XCTAssertEqual(missing?.context["name"] as? String, "Untitled")
    }

    func testRequestRejectsNonSongsAndEmptyIDs() {
        XCTAssertNil(songRadioRequest([:]))
        XCTAssertNil(songRadioRequest(["id": ""]))
        XCTAssertNil(songRadioRequest(["id": "   "]))
        XCTAssertNil(songRadioRequest(["id": "yt:short"]))
        XCTAssertNil(songRadioRequest(["id": "yt:abc123/4-56"]))
        XCTAssertNil(songRadioRequest(["id": "album-1", "browseKind": "albums", "title": "Album"]))
        XCTAssertNil(songRadioRequest(["id": "artist-1", "browseKind": "artists", "title": "Artist"]))
    }

    func testSongRadioWorksWithAutoplayOffWithoutChangingNormalPlayback() {
        let mode = PlaybackMode(["kind": "songRadio", "id": "song"])
        XCTAssertEqual(mode, .songRadio)
        XCTAssertTrue(mode.isStation)
        XCTAssertTrue(mode.canExtend(autoplay: false))
        XCTAssertTrue(mode.canExtend(autoplay: true))
        XCTAssertFalse(PlaybackMode([:]).isStation)
        XCTAssertFalse(PlaybackMode(["kind": "playlists"]).canExtend(autoplay: false))
        XCTAssertTrue(PlaybackMode(["kind": "artists", "artistMode": "radio"]).isStation)
        XCTAssertFalse(PlaybackMode(["kind": "artists", "artistMode": "libraryShuffle"]).isStation)
    }

    func testSongRadioSourceAndHeaderLabels() {
        let context: [String: Any] = [
            "kind": "songRadio",
            "id": "saved-1",
            "name": "Seed Song",
            "artist": "Seed Artist",
        ]
        XCTAssertEqual(queueSourceTitle(context), "From Seed Song Radio")
        for viaRadio in [false, true] {
            XCTAssertEqual(playerHeaderText(context: context, viaRadio: viaRadio),
                           PlayerHeaderText(caption: "PLAYING FROM SONG RADIO", title: "Seed Song"))
        }
        let unnamed: [String: Any] = ["kind": "songRadio", "id": "saved-1", "name": "  "]
        XCTAssertEqual(playerHeaderText(context: unnamed, viaRadio: false), PlayerHeaderText(title: "Now playing"))
    }
}
