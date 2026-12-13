import Foundation
import XCTest
@testable import ZayMusic

final class PlaybackRecoveryTests: XCTestCase {
    func testFirstFailureRetriesSameSongOnceThenSkips() {
        var recovery = PlaybackRecovery()
        XCTAssertEqual(recovery.failure(songID: "a", currentSongID: "a"), .retrySameSong)
        XCTAssertEqual(recovery.failure(songID: "a", currentSongID: "a"), .skipToNext)
        // The next song gets its own single retry.
        XCTAssertEqual(recovery.failure(songID: "b", currentSongID: "b"), .retrySameSong)
    }

    func testStaleFailuresAreIgnoredAndChangeNothing() {
        var recovery = PlaybackRecovery()
        XCTAssertEqual(recovery.failure(songID: "old", currentSongID: "new"), .ignoreStale)
        XCTAssertEqual(recovery.failure(songID: nil, currentSongID: "new"), .ignoreStale)
        XCTAssertEqual(recovery.failure(songID: "", currentSongID: ""), .ignoreStale)
        XCTAssertEqual(recovery, PlaybackRecovery())
        // A stale failure does not spend the current song's retry.
        XCTAssertEqual(recovery.failure(songID: "new", currentSongID: "new"), .retrySameSong)
    }

    func testSkipRunIsBoundedAndThenStops() {
        var recovery = PlaybackRecovery()
        for song in ["a", "b", "c"] {
            XCTAssertEqual(recovery.failure(songID: song, currentSongID: song), .retrySameSong)
            XCTAssertEqual(recovery.failure(songID: song, currentSongID: song), .skipToNext)
        }
        XCTAssertEqual(recovery.consecutiveSkips, PlaybackRecovery.maxConsecutiveSkips)
        // The next broken song still gets its one retry, then recovery stops
        // instead of skipping through the rest of the queue.
        XCTAssertEqual(recovery.failure(songID: "d", currentSongID: "d"), .retrySameSong)
        XCTAssertEqual(recovery.failure(songID: "d", currentSongID: "d"), .stop)
        XCTAssertEqual(recovery.failure(songID: "d", currentSongID: "d"), .stop)
    }

    func testExplicitPlaybackAndCompletionResetTheEpisode() {
        var recovery = PlaybackRecovery()
        _ = recovery.failure(songID: "a", currentSongID: "a")
        _ = recovery.failure(songID: "a", currentSongID: "a")
        XCTAssertEqual(recovery.consecutiveSkips, 1)

        recovery.beginExplicitPlayback()
        XCTAssertEqual(recovery, PlaybackRecovery())
        XCTAssertEqual(recovery.failure(songID: "a", currentSongID: "a"), .retrySameSong)

        _ = recovery.failure(songID: "a", currentSongID: "a")
        recovery.noteSongCompleted()
        XCTAssertEqual(recovery, PlaybackRecovery())
    }
}
