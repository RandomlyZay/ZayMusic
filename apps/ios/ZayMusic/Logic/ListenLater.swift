import Foundation

/// Source playlists remain playable. A dismissal hides an entry without
/// changing its source membership or turning it into an offline song.
struct ListenLaterState {
    private(set) var songs: [[String: Any]] = []
    private(set) var loaded = false
    var saving = false
    private var ids = Set<String>()
    private var videos: [String: String] = [:]
    private var streams: [String: [String: Any]] = [:]
    private var saved = SavedSongs()
    var streamOnlyIDs: Set<String> { Set(streams.keys) }

    init() {}

    init?(data: [String: Any], streams: [String: [String: Any]], saved: SavedSongs) {
        guard let items = data["items"] as? [[String: Any]],
              let videos = data["videos"] as? [String: String] else { return nil }
        self.streams = streams
        self.videos = videos
        self.saved = saved
        for item in items {
            guard let id = item["id"] as? String, !id.isEmpty else { return nil }
            guard let row = streams[id] ?? (id.hasPrefix("yt:") ? item : nil) else { return nil }
            guard ids.insert(id).inserted else { continue }
            songs.append(row)
        }
        loaded = true
    }

    // A preview may be another way of reaching a track already on the server.
    func canonical(_ row: [String: Any]) -> [String: Any] {
        guard let id = row["id"] as? String, let indexed = videos[id] else { return row }
        return streams[indexed] ?? row
    }

    func contains(_ row: [String: Any]) -> Bool {
        guard let id = canonical(row)["id"] as? String else { return false }
        return ids.contains(id)
    }

    func canAdd(_ row: [String: Any]) -> Bool {
        let song = canonical(row)
        guard loaded, isSongRow(song), let id = song["id"] as? String, !id.isEmpty,
              !ids.contains(id), !saved.hasRecording(song) else { return false }
        return streams[id] != nil || (id.hasPrefix("yt:") && videos[id] == nil)
    }

    mutating func apply(_ row: [String: Any], included: Bool) {
        let song = canonical(row)
        guard let id = song["id"] as? String else { return }
        if included {
            if canAdd(song) { ids.insert(id); songs.insert(streams[id] ?? song, at: 0) }
        } else if ids.remove(id) != nil {
            songs.removeAll { $0["id"] as? String == id }
        }
    }
}

func isListenSource(_ label: [String: Any]) -> Bool {
    ["Listen (M)", "Listen (A)"].contains(label["name"] as? String ?? "")
}
