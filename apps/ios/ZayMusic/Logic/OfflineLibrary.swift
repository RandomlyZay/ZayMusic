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
    let removed: Set<String>
    let revision: String
    let cellular: Set<String>
    let initial: Set<String>

    init?(_ response: [String: Any], initialIDs: Set<String>?) {
        guard let songs = response["songs"] as? [[String: Any]],
              let removed = response["removed"] as? [String],
              let revision = response["revision"] as? String, !revision.isEmpty else { return nil }
        var seen = Set<String>()
        var tracks: [Track] = []
        for song in songs {
            guard let id = song["id"] as? String, !id.isEmpty, !id.hasPrefix("yt:"),
                  seen.insert(id).inserted else { return nil }
            let size = (song["size"] as? NSNumber)?.uint64Value ?? 0
            let estimate = UInt64(min(max((song["duration"] as? NSNumber)?.doubleValue ?? 300, 1), 86_400) * 25_000)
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
        initial = (initialIDs ?? seen).intersection(seen)
        cellular = Set(response["singleIds"] as? [String] ?? []).intersection(seen).subtracting(initial)
        self.tracks = tracks.filter(\.liked) + tracks.filter { !$0.liked }
    }

    struct Batch {
        var songs: [[String: Any]] = []
        var storageLimited = false
        var wifiPending = false
        var ready = 0
        var failed = 0
        var active = 0
    }

    /// Keep enough room for iOS and the staged copy during commit. A bounded window avoids
    /// handing thousands of simultaneous tasks to the OS or retrying failures in a loop.
    func batch(marks: [String: DownloadMark], attempted: Set<String>, free: UInt64,
               wifi: Bool, allowCellular: Bool, limit: Int = 24) -> Batch {
        var result = Batch()
        var capacity = free - min(free, 1_000_000_000)
        var candidates: [Track] = []
        for track in tracks {
            let state = marks[track.id]
            let permitted = wifi || (allowCellular && cellular.contains(track.id))
            if state?.ready == true { result.ready += 1 }
            else if state?.active == true {
                // A full window of paused Wi-Fi transfers must not block individual
                // songs saved on the road. Keep their reserved space accounted for.
                if permitted { result.active += 1 } else { result.wifiPending = true }
                capacity -= min(capacity, track.bytes)
            } else if attempted.contains(track.id) {
                result.failed += 1
            } else if !permitted {
                result.wifiPending = true
            } else { candidates.append(track) }
        }
        for track in candidates {
            if result.songs.count + result.active >= limit { break }
            // Below 2 GB remaining only start likes. Never evict an existing download.
            guard (track.liked || capacity >= 1_000_000_000), track.bytes <= capacity / 2 else {
                result.storageLimited = true
                continue
            }
            result.songs.append(track.song)
            capacity -= track.bytes
        }
        return result
    }
}
