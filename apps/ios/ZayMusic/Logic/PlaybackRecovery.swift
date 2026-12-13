import Foundation

/// What to do after the current song fails to play. Recovery is silent: the player
/// retries the same song once, then skips, and stops instead of looping forever.
enum PlaybackFailureAction: Equatable {
    /// The failure belongs to a song that is no longer current (a stale callback).
    case ignoreStale
    /// Rebuild the same song once (an alternate source is used when one exists).
    case retrySameSong
    /// Move to the next song in the queue.
    case skipToNext
    /// Give up for now: pause silently and leave the queue untouched.
    case stop
}

/// Bounded, pure bookkeeping for unavailable playback.
///
/// One automatic retry per song, then a skip. At most `maxConsecutiveSkips`
/// songs may be skipped in a row without a song playing to completion (or a
/// new explicit playback), so a broken server or file cannot burn through a
/// whole queue, and repeat/radio generation cannot loop forever.
struct PlaybackRecovery: Equatable {
    static let maxRetriesPerSong = 1
    static let maxConsecutiveSkips = 3

    private(set) var trackedSongID: String?
    private(set) var retriesUsed = 0
    private(set) var consecutiveSkips = 0

    /// A user-initiated play (row tap, collection, search, next/previous, or
    /// pressing Play after recovery stopped) starts a fresh episode.
    mutating func beginExplicitPlayback() {
        trackedSongID = nil
        retriesUsed = 0
        consecutiveSkips = 0
    }

    /// The previous song reached its end, so later failures belong to a new song
    /// in a healthy queue rather than to a run of broken ones.
    mutating func noteSongCompleted() {
        beginExplicitPlayback()
    }

    /// Decides the recovery for a failure of `songID` while `currentSongID` is
    /// shown. Failures for any other song are stale and change nothing.
    mutating func failure(songID: String?, currentSongID: String) -> PlaybackFailureAction {
        guard let songID, !songID.isEmpty, songID == currentSongID else { return .ignoreStale }
        if trackedSongID != songID {
            trackedSongID = songID
            retriesUsed = 0
        }
        if retriesUsed < Self.maxRetriesPerSong {
            retriesUsed += 1
            return .retrySameSong
        }
        if consecutiveSkips < Self.maxConsecutiveSkips {
            consecutiveSkips += 1
            trackedSongID = nil
            retriesUsed = 0
            return .skipToNext
        }
        return .stop
    }
}
