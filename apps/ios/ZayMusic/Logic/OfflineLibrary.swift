import Foundation

/// Only a validated, complete server response can retire a local download. Missing rows
/// aren't tombstones. All transfers use the same policy on every connection.
struct OfflineLibrary {
    struct Track {
        let id: String
        let song: [String: Any]
        let bytes: UInt64
        let liked: Bool
    }
    let tracks: [Track]
    let labels: [[String: Any]]
    let labelMembers: [String: Set<String>]
    let albumIDs: Set<String>
    let savedSongs: SavedSongs
    let listenLater: ListenLaterState
    let removed: Set<String>
    let revision: String
    init?(_ response: [String: Any], supportsOpus: Bool = true) {
        guard let songs = response["songs"] as? [[String: Any]],
              let removed = response["removed"] as? [String],
              let revision = response["revision"] as? String, !revision.isEmpty else { return nil }
        let later = response["listenLater"] as? [String: Any]
        if response["listenLater"] != nil && later?["streamOnlyIds"] as? [String] == nil { return nil }
        let streamIDs = Set(later?["streamOnlyIds"] as? [String] ?? [])
        var streams: [String: [String: Any]] = [:]
        var seen = Set<String>()
        var tracks: [Track] = []
        for song in songs {
            guard let id = song["id"] as? String, !id.isEmpty, !id.hasPrefix("yt:"),
                  seen.insert(id).inserted else { return nil }
            if streamIDs.contains(id) { streams[id] = song; continue }
            let size = (song["size"] as? NSNumber)?.uint64Value ?? 0
            let lossless = needsPhoneMP4(song) && (!supportsOpus || song["suffix"] as? String != "opus")
            let seconds = min(max((song["duration"] as? NSNumber)?.doubleValue ?? 300, 1), 86_400)
            let estimate = UInt64(seconds * (lossless ? 300_000 : 25_000))
            tracks.append(Track(id: id, song: song, bytes: max(size, estimate),
                                liked: present(song["starred"])))
        }
        let fullLabels = response["labels"] as? [[String: Any]] ?? []
        albumIDs = Set((response["albums"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String })
        labelMembers = Dictionary(fullLabels.compactMap { label -> (String, Set<String>)? in
            guard let id = label["id"] as? String, let songs = label["songIds"] as? [String],
                  !isListenSource(label) else { return nil }
            return (id, Set(songs))
        }, uniquingKeysWith: { first, _ in first })
        labels = fullLabels.map { item in
            var summary = item
            summary.removeValue(forKey: "songIds")
            return summary
        }
        self.removed = Set(removed)
        guard self.removed.isDisjoint(with: seen), !self.removed.contains("") else { return nil }
        self.revision = revision
        guard streams.count == streamIDs.count else { return nil }
        savedSongs = SavedSongs(songs: tracks.map(\.song), removed: self.removed,
                                videos: later?["videos"] as? [String: String] ?? [:])
        if let later {
            guard let state = ListenLaterState(data: later, streams: streams, saved: savedSongs) else { return nil }
            listenLater = state
        } else { listenLater = ListenLaterState() }
        self.tracks = tracks.filter(\.liked) + tracks.filter { !$0.liked }
    }

    /// Only explicit server removals and stream-only IDs can retire local files.
    /// Include dismissed items and interrupted upgrades that may still own audio.
    func obsoleteDownloads(in marks: [String: DownloadMark]) -> Set<String> {
        removed.union(listenLater.streamOnlyIDs).intersection(marks.keys)
    }

    struct Batch {
        var songs: [[String: Any]] = []
        var storageLimited = false
        var ready = 0
        var failed = 0
        var active = 0
    }

    /// Keep enough room for iOS and the staged copy during commit. A bounded window avoids
    /// handing thousands of simultaneous tasks to the OS or retrying failures in a loop.
    func batch(marks: [String: DownloadMark], attempted: Set<String>, free: UInt64, paused: Bool = false, limit: Int = 2) -> Batch {
        var result = Batch()
        var capacity = free - min(free, 1_000_000_000)
        var candidates: [Track] = []
        var upgrades: [Track] = []
        for track in tracks {
            let state = marks[track.id]
            let upgrade = state?.m4a == true && needsPhoneMP4(track.song)
            if state?.ready == true {
                result.ready += 1
                if !upgrade { continue }
            }
            if state?.active == true {
                result.active += 1
                capacity -= min(capacity, track.bytes)
            } else if attempted.contains(track.id) {
                result.failed += 1
            } else if upgrade { upgrades.append(track) }
            else { candidates.append(track) }
        }
        guard !paused else { return result }
        // Fill gaps before upgrading playable AAC copies.
        for track in candidates + upgrades {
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

/// Match a preview that remains on screen after the server files it. Only
/// offer the saved copy's labels when the recording identifies a single song.
struct SavedSongs {
    private var ids: Set<String>?
    private var removed: Set<String>
    private var recordings: [[String]: [[String: Any]]] = [:]

    private var previews: [String: [String: Any]] = [:]

    init(songs: [[String: Any]]? = nil, removed: Set<String> = [], videos: [String: String] = [:]) {
        self.removed = removed
        guard let songs else { return }
        ids = Set(songs.compactMap { $0["id"] as? String })
        if !videos.isEmpty {
            let byID = Dictionary(songs.compactMap { song in
                (song["id"] as? String).map { ($0, song) }
            }, uniquingKeysWith: { first, _ in first })
            previews = videos.compactMapValues { byID[$0] }
        }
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
        if let exact = previews[id], let savedID = exact["id"] as? String, !removed.contains(savedID) { return exact }
        let matches = matchingRecordings(song)
        return matches.count == 1 ? matches[0] : nil
    }

    func hasRecording(_ song: [String: Any]) -> Bool {
        match(song) != nil || !matchingRecordings(song).isEmpty
    }

    private func matchingRecordings(_ song: [String: Any]) -> [[String: Any]] {
        guard let key = Self.key(song), let candidates = recordings[key],
              let length = (song["duration"] as? NSNumber)?.doubleValue, length > 0 else { return [] }
        return candidates.filter { row in
            guard let savedID = row["id"] as? String, !removed.contains(savedID),
                  let duration = (row["duration"] as? NSNumber)?.doubleValue, duration > 0 else { return false }
            return abs(duration - length) <= 2
        }
    }

    mutating func remove(_ retired: [String]) {
        removed.formUnion(retired)
    }

    mutating func restore(_ restored: [String]) {
        removed.subtract(restored)
        ids?.formUnion(restored)
    }
}
