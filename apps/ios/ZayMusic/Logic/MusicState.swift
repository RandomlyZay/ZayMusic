import Foundation
import Observation

/// Only the values read by a view can invalidate it. The player's transport,
/// artwork loaders and other bookkeeping stay outside the observed state.
@MainActor @Observable class MusicState {
    var current = "Nothing playing"
    var playing = false
    var buffering = false
    var autoplay = true
    var currentSong: [String: Any] = [:]
    var playbackEpoch: UInt64 = 0
    var shuffleOn = false
    var repeatMode = "off"
    var radioError = ""
    var loadingStation = false
    var startingStationID: String?
    var playContext: [String: Any] = [:]
    var playbackMode: PlaybackMode { PlaybackMode(playContext) }
    var storageBytes: UInt64 = 0
    var savedSongs = SavedSongs()
    var listenLater = ListenLaterState()
}
