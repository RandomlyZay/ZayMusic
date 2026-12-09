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
