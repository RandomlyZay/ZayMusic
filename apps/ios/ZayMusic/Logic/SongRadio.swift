import Foundation

/// Starts a station from one exact recording. Queue rows carry bookkeeping and
/// playback hints that must not travel to the station request as song metadata.
func songRadioRequest(_ song: [String: Any]) -> (context: [String: Any], selection: [String: Any])? {
    guard isSongRow(song), let id = song["id"] as? String,
          !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    var seed = song
    for key in ["queueLane", "queueIndex", "playlistId", "playlistIndex", "viaRadio"] {
        seed.removeValue(forKey: key)
    }
    let title = (song["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let artist = song["artist"] as? String ?? ""
    let context: [String: Any] = [
        "kind": "songRadio",
        "id": id,
        "name": title.isEmpty ? "Untitled" : title,
        "artist": artist,
    ]
    let selection: [String: Any] = ["op": "songRadio", "songs": [seed]]
    return (context, selection)
}
