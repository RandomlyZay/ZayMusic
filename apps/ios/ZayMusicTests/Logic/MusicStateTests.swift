import Observation
import XCTest
@testable import ZayMusic

final class MusicStateTests: XCTestCase {
    // Match the app's subclass, whose action-only views use unobserved services.
    @MainActor private final class MusicStub: MusicState {
        let artwork = NSObject()
    }

    @MainActor private final class Read {
        var changed = false
        init(_ read: () -> Void) {
            withObservationTracking(read) { [weak self] in
                MainActor.assumeIsolated { self?.changed = true }
            }
        }
    }

    @MainActor func testPlaybackOnlyUpdatesViewsThatReadIt() async {
        let music = MusicStub()
        let art = Read { _ = music.artwork }
        let labels = Read { _ = music.savedSongs }
        let later = Read { _ = music.listenLater.songs }
        let track = Read { _ = music.currentSong["id"] }
        let controls = Read { _ = music.playing }
        music.playing = true
        XCTAssertTrue(controls.changed)
        XCTAssertFalse(track.changed)
        music.currentSong = ["id": "selected"]
        XCTAssertTrue(track.changed)
        XCTAssertFalse(labels.changed)
        XCTAssertFalse(later.changed)
        XCTAssertFalse(art.changed)
    }

    @MainActor func testNewPlayClearsScrubbingEvenWhenTheSongRepeats() async {
        let music = MusicStub()
        let play = Read { _ = music.playbackEpoch }
        let labels = Read { _ = music.savedSongs }
        music.playbackEpoch += 1
        XCTAssertTrue(play.changed)
        XCTAssertFalse(labels.changed)
    }

    @MainActor func testLibraryEditsDoNotInvalidatePlaybackControlsOrCovers() async {
        let music = MusicStub()
        let art = Read { _ = music.artwork }
        let labels = Read { _ = music.savedSongs }
        let later = Read { _ = music.listenLater.songs }
        let controls = Read { _ = (music.playing, music.playContext, music.shuffleOn, music.repeatMode) }
        music.savedSongs = SavedSongs(songs: [["id": "saved"]])
        XCTAssertTrue(labels.changed)
        XCTAssertFalse(later.changed)
        music.listenLater.saving = true
        XCTAssertTrue(later.changed)
        music.storageBytes = 1024
        XCTAssertFalse(controls.changed)
        XCTAssertFalse(art.changed)
    }
}
