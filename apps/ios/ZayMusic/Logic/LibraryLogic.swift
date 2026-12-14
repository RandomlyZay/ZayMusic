import Foundation

/// What an empty list says and what the owner can do next. Every screen gets its own sentence.
struct ListEmptyState: Equatable {
    enum Action: Equatable { case none, newPlaylist, search }
    let title: String
    let message: String
    var action: Action = .none
}

/// The new playlist's id from the core's create response, wherever the server puts it.
func createdPlaylistID(_ response: [String: Any]?) -> String? {
    guard let response else { return nil }
    for value in [response["playlist"] as? [String: Any], response] {
        if let id = value?["id"] as? String, !id.isEmpty { return id }
    }
    return nil
}

/// Millisecond stamps arrive as JSON numbers; anything else ranks last.
private func libraryStamp(_ value: Any?) -> Int {
    guard let value else { return 0 }
    if let number = value as? Int { return number }
    if let number = value as? Double { return Int(number) }
    if let number = value as? NSNumber { return number.intValue }
    if let text = value as? String { return Int(text) ?? 0 }
    return 0
}

private func libraryName(_ row: [String: Any]) -> String {
    (row["name"] as? String ?? rowTitle(row)).lowercased()
}

/// The Library list as the chips, sort menu and search field show it. Done on the phone so the
/// core's page is fetched once and nothing blanks between taps. Mirrors the core's own order:
/// Liked Songs stays pinned, then the chosen kinds by recency or name.
func libraryRows(_ rows: [[String: Any]], filter: String?, sort: String, text: String) -> [[String: Any]] {
    let needle = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let sortByName = sort == "name"
    let rankByAdded = sort == "added"
    var kept: [(liked: Bool, rank: Int, name: String, offset: Int, row: [String: Any])] = []
    kept.reserveCapacity(rows.count)
    for (offset, row) in rows.enumerated() {
        let kind = row["browseKind"] as? String ?? ""
        // Liked Songs is pinned above every filter, as in Spotify's Library.
        if let filter, filter != "all", kind != filter, kind != "liked" { continue }
        if !needle.isEmpty {
            let haystack = "\(row["name"] as? String ?? "") \(row["artist"] as? String ?? "")".lowercased()
            guard haystack.contains(needle) else { continue }
        }
        let liked = kind == "liked"
        let rank: Int
        if liked || sortByName {
            rank = 0
        } else if rankByAdded {
            rank = libraryStamp(row["addedAt"])
        } else {
            rank = max(libraryStamp(row["addedAt"]), libraryStamp(row["playedAt"]))
        }
        kept.append((liked, rank, libraryName(row), offset, row))
    }
    kept.sort { first, second in
        if first.liked != second.liked { return first.liked }
        if !first.liked, !sortByName, first.rank != second.rank { return first.rank > second.rank }
        if first.name != second.name { return first.name < second.name }
        return first.offset < second.offset
    }
    return kept.map(\.row)
}

/// Copy under the chips when the chosen filter has nothing in it yet.
func libraryEmptyState(filter: String?, text: String) -> ListEmptyState {
    guard text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        return ListEmptyState(title: "No matches in Your Library", message: "Try another word, or clear the search.")
    }
    switch filter {
    case "playlists":
        return ListEmptyState(title: "No labels yet", message: "Choose + on a song to give it a label.", action: .newPlaylist)
    case "albums":
        return ListEmptyState(title: "No saved albums yet", message: "Save an album to find it here.", action: .search)
    case "artists":
        return ListEmptyState(title: "No followed artists yet", message: "Follow artists to find them here.", action: .search)
    default:
        return ListEmptyState(title: "", message: "Your labels, albums and artists appear here.", action: .newPlaylist)
    }
}

/// Copy for the browse lists that Search opens. Never the same "Nothing here yet" everywhere.
func catalogListEmptyState(page: String) -> ListEmptyState {
    switch page {
    case "All Albums":
        return ListEmptyState(title: "No albums in your library", message: "Albums you save appear here.")
    case "All Artists":
        return ListEmptyState(title: "No artists in your library", message: "Artists you follow appear here.")
    case "Songs":
        return ListEmptyState(title: "No songs in your library", message: "Save songs and they appear here.")
    case "Genres":
        return ListEmptyState(title: "No genres yet", message: "Genres come from your music's tags.")
    case "Albums":
        return ListEmptyState(title: "No saved albums yet", message: "Albums you save appear here.")
    case "Artists":
        return ListEmptyState(title: "No followed artists yet", message: "Artists you follow appear here.")
    case "Playlists":
        return ListEmptyState(title: "No labels yet", message: "Make one from Your Library.")
    case "Recently Added":
        return ListEmptyState(title: "Nothing added recently", message: "New albums appear here when your library changes.")
    case "Recently Played":
        return ListEmptyState(title: "No recent albums", message: "Albums you play appear here.")
    case "Recent Songs":
        return ListEmptyState(title: "No listening history yet", message: "Songs you play appear here.")
    case "Recent Collections":
        return ListEmptyState(title: "No recent collections", message: "Labels and albums you play appear here.")
    default:
        return ListEmptyState(title: "Nothing here yet", message: "This list is empty.")
    }
}
