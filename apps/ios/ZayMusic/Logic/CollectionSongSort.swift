import Foundation

/// A refresh can replace an entire list without changing its length or IDs.
/// Only the revision, sort and search fields determine the visible ordering.
struct CollectionOrder: Equatable {
    let revision: Int
    let sort: CollectionSongSort
    let query: String
    let liked: Bool

    func prepare(_ rows: [[String: Any]]) -> OrderedSongs {
        let entries = sort.entries(playableRows(rows), matching: query, liked: liked)
        let songs = entries.map(\.value)
        return OrderedSongs(order: self, entries: entries, songs: songs, warmIDs: previewWarmIDs(songs))
    }
}

/// A row tap, the header play button and preview preparation must all use
/// the exact list displayed, even while the next search is being prepared.
struct OrderedSongs {
    let order: CollectionOrder
    let entries: [CatalogRow]
    let songs: [[String: Any]]
    let warmIDs: [String]
}

/// One worker per open list bounds the work when the user types quickly.
/// Cancelled requests waiting for a previous sort never start another sort.
actor CollectionSongWorker {
    func prepare(_ order: CollectionOrder, rows: [[String: Any]]) -> OrderedSongs? {
        guard !Task.isCancelled else { return nil }
        let list = order.prepare(rows)
        return Task.isCancelled ? nil : list
    }
}

enum CollectionSongSort: String, CaseIterable, Identifiable {
    case custom, recentlyAdded, title, artist, album

    var id: Self { self }

    var label: String {
        switch self {
        case .custom: return "Original order"
        case .recentlyAdded: return "Recently added"
        case .title: return "Title"
        case .artist: return "Artist"
        case .album: return "Album"
        }
    }

    func entries(_ songs: [[String: Any]], matching query: String, liked: Bool) -> [CatalogRow] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // Unsearched original order already has the exact identities and indices wanted.
        if self == .custom, query.isEmpty {
            return CatalogRow.entries(songs, kind: "songs")
        }
        let matches = CatalogRow.entries(songs, kind: "songs").filter { entry in
            guard !query.isEmpty else { return true }
            let value = entry.value
            if rowTitle(value).localizedStandardContains(query) { return true }
            if let artist = value["artist"] as? String, artist.localizedStandardContains(query) { return true }
            if let album = value["album"] as? String, album.localizedStandardContains(query) { return true }
            return false
        }
        let ordered: [CatalogRow]
        switch self {
        case .custom:
            ordered = matches
        case .recentlyAdded:
            let ranked = matches.enumerated().map { offset, row in
                (offset: offset, date: addedDate(row.value, liked: liked), row: row)
            }
            ordered = ranked.sorted { lhs, rhs in
                if lhs.date == rhs.date { return lhs.offset < rhs.offset }
                return (lhs.date ?? .distantPast) > (rhs.date ?? .distantPast)
            }.map(\.row)
        case .title, .artist, .album:
            let keyed = matches.enumerated().map { offset, row in
                (offset: offset, key: sortText(row.value), row: row)
            }
            ordered = keyed.sorted { lhs, rhs in
                if lhs.key.isEmpty != rhs.key.isEmpty { return !lhs.key.isEmpty }
                let order = lhs.key.localizedStandardCompare(rhs.key)
                return order == .orderedSame ? lhs.offset < rhs.offset : order == .orderedAscending
            }.map(\.row)
        }
        return ordered.enumerated().map { index, entry in
            CatalogRow(id: entry.id, index: index, value: entry.value)
        }
    }

    private func sortText(_ song: [String: Any]) -> String {
        self == .title ? rowTitle(song) : song[rawValue] as? String ?? ""
    }

    private func addedDate(_ song: [String: Any], liked: Bool) -> Date? {
        // The library supplies `created` for when a song was added. Likes have their own timestamp.
        let fields = liked ? ["starred", "created"] : ["addedAt", "created"]
        for field in fields {
            if let timestamp = song[field] as? NSNumber {
                let time = timestamp.doubleValue
                if time.isFinite, time > 0 {
                    return Date(timeIntervalSince1970: time >= 1e11 ? time / 1_000 : time)
                }
            }
            if let text = song[field] as? String {
                if let date = try? Date(text, strategy: .iso8601) { return date }
                if let date = try? Date(text, strategy: .iso8601.time(includingFractionalSeconds: true)) { return date }
            }
        }
        return nil
    }
}

/// SwiftUI reports the insertion offset before removing the dragged row.
func playlistMoveTarget(from: Int, destination: Int, count: Int) -> Int? {
    guard (0..<count).contains(from), (0...count).contains(destination) else { return nil }
    let target = destination > from ? destination - 1 : destination
    return target == from ? nil : target
}
