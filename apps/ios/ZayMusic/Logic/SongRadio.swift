import Foundation

func canStartSongRadio(_ song: [String: Any]) -> Bool {
    guard isSongRow(song), let id = song["id"] as? String else { return false }
    if id.hasPrefix("yt:") {
        let video = id.dropFirst(3)
        return video.utf8.count == 11 && video.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_")
        }
    }
    return !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
}

/// Starts a station from one exact recording. Queue rows carry bookkeeping and
/// playback hints that must not travel to the station request as song metadata.
func songRadioRequest(_ song: [String: Any]) -> (context: [String: Any], selection: [String: Any])? {
    guard canStartSongRadio(song), let id = song["id"] as? String else { return nil }
    var seed = song
    for key in ["queueLane", "queueIndex", "playlistId", "playlistIndex", "viaRadio", "autoplay"] {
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
