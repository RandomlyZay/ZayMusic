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
    private(set) var labels: [[String: Any]]
    private(set) var labelMembers: [String: Set<String>]
    let albumIDs: Set<String>
    let followedArtistIDs: Set<String>?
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
            // Original Opus always budgets like a raw original file; supportsOpus
            // only affects streaming. Other phone formats keep their prior path.
            let lossless = needsPhoneMP4(song) && song["suffix"] as? String != "opus"
            let seconds = min(max((song["duration"] as? NSNumber)?.doubleValue ?? 300, 1), 86_400)
            let estimate = UInt64(seconds * (lossless ? 300_000 : 25_000))
            tracks.append(Track(id: id, song: song, bytes: max(size, estimate),
                                liked: present(song["starred"])))
        }
        let fullLabels = response["labels"] as? [[String: Any]] ?? []
        albumIDs = Set((response["albums"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String })
        followedArtistIDs = (response["artists"] as? [[String: Any]]).map { artists in
            Set(artists.compactMap { $0["id"] as? String })
        }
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

    /// Label-sheet rows from the synced summaries and membership sets, ready
    /// without touching disk or network. Distinct matches only: the first
    /// summary for an ID wins, source playlists are filtered out, and each
    /// row carries `contains` plus the matched subset as `matchedIds`.
    func labelChoices(forSongIDs songIDs: [String]) -> [[String: Any]] {
        let distinct = Self.distinctIDs(songIDs)
        var seen = Set<String>()
        var rows: [[String: Any]] = []
        for label in labels {
            guard let id = label["id"] as? String, !id.isEmpty, seen.insert(id).inserted,
                  !isListenSource(label) else { continue }
            let members = labelMembers[id] ?? []
            let matched = distinct.filter { members.contains($0) }
            var choice = label
            choice["contains"] = matched.count
            choice["matchedIds"] = matched
            if choice["songCount"] as? Int == nil, labelMembers[id] != nil {
                choice["songCount"] = members.count
            }
            rows.append(choice)
        }
        return rows
    }

    /// Fold a server-confirmed membership edit into the in-memory sets so an
    /// immediate reopen never reads stale checkmarks. Unknown labels are
    /// left for the caller to invalidate instead.
    mutating func applyLabelMembership(playlistID: String, songIDs: [String], added: Bool) {
        guard let index = labels.firstIndex(where: { $0["id"] as? String == playlistID }) else { return }
        let ids = Set(Self.distinctIDs(songIDs))
        var members = labelMembers[playlistID] ?? []
        let before = members.count
        if added { members.formUnion(ids) } else { members.subtract(ids) }
        labelMembers[playlistID] = members
        if let count = labels[index]["songCount"] as? Int {
            labels[index]["songCount"] = max(0, count + members.count - before)
        }
    }

    /// A just-created label joins the summaries empty; its queued add
    /// follows as a confirmed membership edit.
    mutating func registerCreatedLabel(id: String, name: String) {
        guard !id.isEmpty, !isListenSource(["name": name]),
              !labels.contains(where: { $0["id"] as? String == id }) else { return }
        labels.insert(["id": id, "name": name, "songCount": 0], at: 0)
        labelMembers[id] = []
    }

    static func distinctIDs(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// A queued preview has actually arrived only when every resolved
    /// library ID appears in the label's confirmed matches. A finished
    /// download job alone never proves membership.
    static func downloadArrived(matchedIDs: [String], requiredIDs: Set<String>) -> Bool {
        !requiredIDs.isEmpty && requiredIDs.isSubset(of: Set(distinctIDs(matchedIDs)))
    }

    /// Only explicit server removals and stream-only IDs can retire local files.
    /// Include dismissed items and interrupted upgrades that may still own audio.
    func obsoleteDownloads(in marks: [String: DownloadMark]) -> Set<String> {
        removed.union(listenLater.streamOnlyIDs).intersection(marks.keys)
    }

    /// A prior .mp4 or .m4a copy of an Opus source is upgraded to the compact
    /// original. Other formats keep their existing original-quality behavior:
    /// native m4a/FLAC stay untouched and old phone m4a copies of ogg/webm upgrade.
    private func needsUpgrade(_ track: Track, mark: DownloadMark?) -> Bool {
        guard let mark else { return false }
        if track.song["suffix"] as? String == "opus" {
            return mark.m4a || mark.mp4
        }
        return mark.m4a && needsPhoneMP4(track.song)
    }

    /// The current phone file is ready and needs no replacement.
    private func isCurrent(_ track: Track, mark: DownloadMark?) -> Bool {
        guard let mark, mark.settled else { return false }
        if track.song["suffix"] as? String == "opus" {
            return !mark.m4a && !mark.mp4
        }
        return !mark.m4a
    }

    /// Ready songs whose retry debt may be cleared. Retained old copies and
    /// unfinished replacements keep their attempt count so failures cannot loop.
    func settledDownloads(in marks: [String: DownloadMark]) -> [String] {
        let byID = Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return marks.compactMap { id, mark in
            guard mark.settled else { return nil }
            if let track = byID[id], needsUpgrade(track, mark: mark) { return nil }
            return id
        }
    }

    struct Batch {
        var songs: [[String: Any]] = []
        var storageLimited = false
        var ready = 0
        var failed = 0
        var active = 0
        var optimizingTotal = 0
        var optimized = 0

        var optimizing: Int { max(0, optimizingTotal - optimized) }

        /// Keep progress visible while a fully downloaded catalog is optimized,
        /// and never call it complete while a replacement is still pending.
        func status(total: Int) -> String {
            if storageLimited { return "Low storage • Liked Songs first" }
            if total > 0, ready >= total, optimizing > 0 {
                return "Optimizing downloads • \(optimized) of \(optimizingTotal)"
            }
            if active > 0 || !songs.isEmpty || ready < total { return "Syncing your library" }
            return total > 0 ? "Available offline" : "Save music to listen offline"
        }
    }

    /// Keep enough room for iOS and the staged copy during commit. A bounded window avoids
    /// handing thousands of simultaneous tasks to the OS or retrying failures in a loop.
    func batch(marks: [String: DownloadMark], attempted: Set<String>, free: UInt64, paused: Bool = false, limit: Int = 2) -> Batch {
        var result = Batch()
        var capacity = free - min(free, 1_000_000_000)
        var candidates: [Track] = []
        var inflatedUpgrades: [Track] = []
        var legacyUpgrades: [Track] = []
        for track in tracks {
            let state = marks[track.id]
            let upgrade = needsUpgrade(track, mark: state)
            if needsPhoneMP4(track.song) {
                result.optimizingTotal += 1
                if isCurrent(track, mark: state) { result.optimized += 1 }
            }
            if state?.ready == true { result.ready += 1 }
            if state?.active == true {
                result.active += 1
                capacity -= min(capacity, track.bytes)
                continue
            }
            if state?.settled == true && !upgrade { continue }
            if attempted.contains(track.id) {
                result.failed += 1
                continue
            }
            if upgrade {
                if state?.mp4 == true { inflatedUpgrades.append(track) }
                else { legacyUpgrades.append(track) }
            } else {
                candidates.append(track)
            }
        }
        guard !paused else { return result }
        // Normally fill missing songs before upgrades. When storage is tight,
        // reclaim inflated old mp4s first, then keep likes before other upgrades.
        let tight = capacity < 1_000_000_000
        let ordered = tight
            ? inflatedUpgrades + candidates + legacyUpgrades
            : candidates + inflatedUpgrades + legacyUpgrades
        for track in ordered {
            if result.songs.count + result.active >= limit { break }
            let isUpgrade = needsUpgrade(track, mark: marks[track.id])
            // Below 2 GB remaining only start likes or replacement upgrades.
            // Never evict an existing download; staging and the hard reserve still apply.
            guard isUpgrade || track.liked || capacity >= 1_000_000_000,
                  track.bytes <= capacity / 2 else {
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
