import Foundation

/// Only a validated, complete server response can retire a local download. Missing rows
/// aren't tombstones. Initial libraries never use cellular, even across app launches.
struct OfflineLibrary {
    struct Track {
        let id: String
        let song: [String: Any]
        let bytes: UInt64
        let liked: Bool
    }
    let tracks: [Track]
    let labels: [[String: Any]]
    let savedSongs: SavedSongs
    let removed: Set<String>
    let revision: String
    let cellular: Set<String>
    let initial: Set<String>

    init?(_ response: [String: Any], initialIDs: Set<String>?, supportsOpus: Bool = true) {
        guard let songs = response["songs"] as? [[String: Any]],
              let removed = response["removed"] as? [String],
              let revision = response["revision"] as? String, !revision.isEmpty else { return nil }
        var seen = Set<String>()
        var tracks: [Track] = []
        for song in songs {
            guard let id = song["id"] as? String, !id.isEmpty, !id.hasPrefix("yt:"),
                  seen.insert(id).inserted else { return nil }
            let size = (song["size"] as? NSNumber)?.uint64Value ?? 0
            let lossless = needsPhoneMP4(song) && (!supportsOpus || song["suffix"] as? String != "opus")
            let seconds = min(max((song["duration"] as? NSNumber)?.doubleValue ?? 300, 1), 86_400)
            let estimate = UInt64(seconds * (lossless ? 300_000 : 25_000))
            tracks.append(Track(id: id, song: song, bytes: max(size, estimate),
                                liked: present(song["starred"])))
        }
        labels = (response["labels"] as? [[String: Any]] ?? []).map { item in
            var summary = item
            summary.removeValue(forKey: "songIds")
            return summary
        }
        self.removed = Set(removed)
        guard self.removed.isDisjoint(with: seen), !self.removed.contains("") else { return nil }
        self.revision = revision
        savedSongs = SavedSongs(songs: songs, removed: self.removed)
        initial = (initialIDs ?? seen).intersection(seen)
        cellular = Set(response["singleIds"] as? [String] ?? []).intersection(seen).subtracting(initial)
        self.tracks = tracks.filter(\.liked) + tracks.filter { !$0.liked }
    }

    struct Batch {
        var songs: [[String: Any]] = []
        var upgrades = Set<String>()
        var storageLimited = false
        var wifiPending = false
        var ready = 0
        var failed = 0
        var active = 0
    }

    /// Keep enough room for iOS and the staged copy during commit. A bounded window avoids
    /// handing thousands of simultaneous tasks to the OS or retrying failures in a loop.
    func batch(marks: [String: DownloadMark], attempted: Set<String>, free: UInt64,
               wifi: Bool, allowCellular: Bool, limit: Int = 2) -> Batch {
        var result = Batch()
        var capacity = free - min(free, 1_000_000_000)
        var candidates: [Track] = []
        var upgrades: [Track] = []
        for track in tracks {
            let state = marks[track.id]
            let upgrade = state?.m4a == true && needsPhoneMP4(track.song)
            let permitted = wifi || (!upgrade && allowCellular && cellular.contains(track.id))
            if state?.ready == true {
                result.ready += 1
                if !upgrade { continue }
            }
            if state?.active == true {
                // A full window of paused Wi-Fi transfers must not block individual
                // songs saved on the road. Keep their reserved space accounted for.
                if permitted { result.active += 1 } else { result.wifiPending = true }
                capacity -= min(capacity, track.bytes)
            } else if attempted.contains(track.id) {
                result.failed += 1
            } else if !permitted {
                result.wifiPending = true
            } else if upgrade { upgrades.append(track) }
            else { candidates.append(track) }
        }
        // Fill gaps before upgrading playable AAC copies, always over Wi-Fi.
        for track in candidates + upgrades {
            if result.songs.count + result.active >= limit { break }
            // Below 2 GB remaining only start likes. Never evict an existing download.
            guard (track.liked || capacity >= 1_000_000_000), track.bytes <= capacity / 2 else {
                result.storageLimited = true
                continue
            }
            if marks[track.id]?.m4a == true { result.upgrades.insert(track.id) }
            result.songs.append(track.song)
            capacity -= track.bytes
        }
        return result
    }
}

/// Match a preview that remains on screen after the server files it. Only
/// offer the saved copy's labels when the recording identifies a single song.
struct SavedSongs {
    private var ids: Set<String>?
    private var removed: Set<String>
    private var recordings: [[String]: [[String: Any]]] = [:]

    init(songs: [[String: Any]]? = nil, removed: Set<String> = []) {
        self.removed = removed
        guard let songs else { return }
        ids = Set(songs.compactMap { $0["id"] as? String })
        for song in songs {
            if let key = Self.key(song) { recordings[key, default: []].append(song) }
        }
    }

    private static func key(_ song: [String: Any]) -> [String]? {
        guard let title = song["title"] as? String, let artist = song["artist"] as? String else { return nil }
        let parts = [title, artist].map { $0.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        return parts.contains("") ? nil : parts
    }

    func match(_ song: [String: Any]) -> [String: Any]? {
        guard isSongRow(song), let id = song["id"] as? String, !id.isEmpty else { return nil }
        if isLibrarySong(song) {
            // Before first sync, offline rows already carry their library IDs.
            return !removed.contains(id) && (ids?.contains(id) ?? true) ? song : nil
        }
        guard let key = Self.key(song), let candidates = recordings[key],
              let length = (song["duration"] as? NSNumber)?.doubleValue, length > 0 else { return nil }
        let matches = candidates.filter { row in
            guard let savedID = row["id"] as? String, !removed.contains(savedID),
                  let duration = (row["duration"] as? NSNumber)?.doubleValue, duration > 0 else { return false }
            return abs(duration - length) <= 2
        }
        return matches.count == 1 ? matches[0] : nil
    }

    mutating func remove(_ retired: [String]) {
        removed.formUnion(retired)
    }

    mutating func restore(_ restored: [String]) {
        removed.subtract(restored)
        ids?.formUnion(restored)
    }
}
