import Foundation

/// A label sheet's deduplicated playable rows and the stable sorted identity
/// its outbox edits are matched against.
struct PlaylistSheetSource {
    let songs: [[String: Any]]
    let selectionKey: [String]

    init(_ songs: [[String: Any]]) {
        var rows: [[String: Any]] = []
        var key: [String] = []
        var seen: Set<String> = []
        rows.reserveCapacity(songs.count)
        key.reserveCapacity(songs.count)
        for song in songs where isSongRow(song) {
            guard let id = song["id"] as? String, !id.isEmpty,
                  seen.insert(id).inserted else { continue }
            rows.append(song)
            key.append(id)
        }
        self.songs = rows
        selectionKey = key.sorted()
    }
}

enum PlaylistSheetLogic {
    /// Applies resolved preview IDs and deduplicates in one pass.
    static func applying(_ resolved: [String: String], to songs: [[String: Any]]) -> [[String: Any]] {
        var rows: [[String: Any]] = []
        var seen: Set<String> = []
        rows.reserveCapacity(songs.count)
        for song in songs where isSongRow(song) {
            guard let sourceID = song["id"] as? String, !sourceID.isEmpty else { continue }
            let id = resolved[sourceID] ?? sourceID
            guard !id.isEmpty, seen.insert(id).inserted else { continue }
            if id == sourceID {
                rows.append(song)
            } else {
                var mapped = song
                mapped["id"] = id
                rows.append(mapped)
            }
        }
        return rows
    }

    static func hasPreviews(_ songs: [[String: Any]]) -> Bool {
        songs.contains { !isLibrarySong($0) }
    }

    /// Recently played playlists first, preserving the input order for ties
    /// and playlists without a recent position. Source playlists are hidden.
    static func ordered<S: Sequence>(_ rows: [[String: Any]], recent: S) -> [[String: Any]] where S.Element == String {
        var rank: [String: Int] = [:]
        rank.reserveCapacity(recent.underestimatedCount)
        for (index, id) in recent.enumerated() where rank[id] == nil { rank[id] = index }
        return rows.enumerated().filter { !isListenSource($0.element) }.sorted { first, second in
            let a = rank[first.element["id"] as? String ?? ""] ?? Int.max
            let b = rank[second.element["id"] as? String ?? ""] ?? Int.max
            return a == b ? first.offset < second.offset : a < b
        }.map(\.element)
    }
}
