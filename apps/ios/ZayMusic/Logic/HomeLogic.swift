import Foundation

/// Home's greeting follows the listener's local hour, like Spotify's.
func homeGreeting(hour: Int) -> String {
    switch ((hour % 24) + 24) % 24 {
    case 5..<12: return "Good morning"
    case 12..<18: return "Good afternoon"
    default: return "Good evening"
    }
}

/// One shelf of the Home page as the core sends it (`extra.shelves`).
struct HomeShelf: Identifiable {
    let id: String
    let title: String
    /// `collections` for art cards, `songs` for the paged song list.
    let kind: String
    let items: [[String: Any]]
}

/// Shelves in the core's order. Empty shelves are hidden rather than shown with a title.
func homeShelves(_ extra: [String: Any]) -> [HomeShelf] {
    (extra["shelves"] as? [[String: Any]] ?? []).compactMap { shelf in
        guard let id = shelf["id"] as? String, !id.isEmpty,
              let title = shelf["title"] as? String, !title.isEmpty,
              let kind = shelf["kind"] as? String, ["collections", "songs"].contains(kind),
              let items = shelf["items"] as? [[String: Any]], !items.isEmpty
        else { return nil }
        return HomeShelf(id: id, title: title, kind: kind, items: items)
    }
}

/// The rows of a paged song shelf, three per page like Apple Music's top songs.
func homeSongPages(_ count: Int, rowsPerPage: Int = 3) -> [Range<Int>] {
    guard count > 0 else { return [] }
    let size = max(1, rowsPerPage)
    return stride(from: 0, to: count, by: size).map { start in
        start..<min(count, start + size)
    }
}

/// Pin Liked Songs and leave room for a label even after a run of album plays.
func quickPlayItems(recent: [[String: Any]], labels: [[String: Any]]) -> [[String: Any]] {
    let liked = ["kind": "liked", "id": "liked", "name": "Liked Songs"]
    var choices: [[String: Any]] = [liked]
    let fresh = Dictionary(labels.compactMap { label -> (String, [String: Any])? in
        guard let id = label["id"] as? String else { return nil }
        var label = label
        label["kind"] = "playlists"
        return (id, label)
    }, uniquingKeysWith: { first, _ in first })
    let recentLabel = recent.first { $0["kind"] as? String == "playlists" }
    let firstLabel = recentLabel ?? labels.first
    var seen: Set<String> = []
    for item in [firstLabel].compactMap({ $0 }) + recent + labels {
        guard let id = item["id"] as? String else { continue }
        let kind = item["kind"] as? String ?? "playlists"
        guard ["playlists", "albums", "artists", "newAlbums"].contains(kind),
              seen.insert(kind + ":" + id).inserted else { continue }
        if kind == "playlists" {
            if !fresh.isEmpty && fresh[id] == nil { continue }
            choices.append(fresh[id] ?? item)
        } else { choices.append(item) }
        if choices.count == 6 { break }
    }
    return choices
}

/// Shortcut tiles already cover recently played collections. Limit secondary shelves
/// and put recent songs above discovery, so the first screen always has a way back in.
func listeningShelves(_ extra: [String: Any]) -> [HomeShelf] {
    let all = homeShelves(extra)
    let order = ["recentlyPlayedSongs", "rediscover", "topSongs", "recentlyAddedAlbums"]
    let sorted = order.compactMap { id in all.first { $0.id == id } }
    return sorted.prefix(3).map { shelf in
        let title = shelf.id == "recentlyPlayedSongs" ? "Recently played" : shelf.title
        return HomeShelf(id: shelf.id, title: title, kind: shelf.kind, items: Array(shelf.items.prefix(9)))
    }
}
