import Foundation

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
        let matches = CatalogRow.entries(songs, kind: "songs").filter { entry in
            if query.isEmpty { return true }
            let fields = [rowTitle(entry.value), entry.value["artist"] as? String, entry.value["album"] as? String]
            return fields.compactMap { $0 }.contains { $0.localizedStandardContains(query) }
        }
        let ordered: [CatalogRow]
        switch self {
        case .custom:
            ordered = matches
        case .recentlyAdded:
            let dates = matches.map { addedDate($0.value, liked: liked) }
            ordered = matches.indices.sorted { lhs, rhs in
                let first = dates[lhs]
                let second = dates[rhs]
                if first == second { return lhs < rhs }
                return (first ?? .distantPast) > (second ?? .distantPast)
            }.map { matches[$0] }
        case .title, .artist, .album:
            ordered = matches.sorted {
                let first = sortText($0.value)
                let second = sortText($1.value)
                if first.isEmpty != second.isEmpty { return !first.isEmpty }
                let order = first.localizedStandardCompare(second)
                return order == .orderedSame ? $0.index < $1.index : order == .orderedAscending
            }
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
