import Foundation

/// The two artist release shelves. Release rows keep their own `browseKind`;
/// local rows fall back to the ordinary album collection kind.
enum ArtistReleaseShelf: String, Hashable {
    case albums
    case singles

    var title: String {
        switch self {
        case .albums: return "Albums"
        case .singles: return "Singles & EPs"
        }
    }

    var fallbackKind: String { "albums" }
}

/// Listener counts arrive as a number such as "70.6M"; some responses already name the unit.
func artistListenersLabel(_ raw: String?) -> String? {
    guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
    if text.localizedCaseInsensitiveContains("listener") { return text }
    return "\(text) monthly listeners"
}

/// Header facts from real catalog data. Library artists count releases; remote artists count songs.
func artistMetaText(context: [String: Any], hasCopy: Bool, releaseCount: Int, songCount: Int,
                    pending: Bool = false) -> String {
    var parts: [String] = []
    if let listeners = artistListenersLabel(context["monthlyListeners"] as? String) { parts.append(listeners) }
    if hasCopy {
        if context["remote"] as? Bool == true {
            parts.append("\(songCount) song\(songCount == 1 ? "" : "s")")
        } else {
            let contextCount = (context["albumCount"] as? Int).flatMap { $0 > 0 ? $0 : nil }
            let count = contextCount.map { max(releaseCount, $0) } ?? (releaseCount > 0 ? releaseCount : (pending ? nil : 0))
            if let count {
                parts.append("\(count) release\(count == 1 ? "" : "s")")
            }
        }
    }
    return parts.joined(separator: " · ")
}

/// Release rows may name the title `album` or `title`, and remote albums may only carry `browseId`.
func artistReleaseRows(_ releases: [[String: Any]]) -> [[String: Any]] {
    releases.map { release in
        var row = release
        if !present(row["title"]) && !present(row["name"]) {
            let title = artistReleaseTitle(release)
            if title != "Untitled" { row["title"] = title }
        }
        if !present(row["id"]), let browseId = row["browseId"] as? String, !browseId.isEmpty {
            row["id"] = browseId
        }
        return row
    }
}

func artistReleaseTitle(_ release: [String: Any]) -> String {
    for key in ["title", "name", "album"] {
        if let value = release[key] as? String,
           !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return value
        }
    }
    return "Untitled"
}

func artistReleaseYear(_ release: [String: Any]) -> Int? {
    let dates = ["originalReleaseDate", "releaseDate"].compactMap { release[$0] as? [String: Any] }
    for value in [release["year"]] + dates.map({ $0["year"] }) {
        if let year = value as? Int, year > 0 { return year }
        if let number = value as? NSNumber, number.intValue > 0 { return number.intValue }
        if let text = value as? String, let year = Int(text), year > 0 { return year }
    }
    return nil
}

func artistReleaseType(_ release: [String: Any], shelf: ArtistReleaseShelf) -> String {
    var types: [String] = []
    if let list = release["releaseTypes"] as? [String] { types += list }
    if let single = release["releaseTypes"] as? String { types.append(single) }
    if let single = release["releaseType"] as? String { types.append(single) }
    let normalized = types.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    if normalized.contains(where: { $0 == "ep" || $0 == "extended play" }) { return "EP" }
    if normalized.contains(where: { $0 == "single" || $0 == "singles" }) { return "Single" }
    if normalized.contains(where: { $0 == "album" || $0 == "albums" }) { return "Album" }
    if normalized.contains(where: { $0 == "compilation" }) { return "Compilation" }
    switch shelf {
    case .albums:
        return "Album"
    case .singles:
        if let count = artistReleaseSongCount(release), count > 1 { return "EP" }
        return "Single"
    }
}

private func artistReleaseSongCount(_ release: [String: Any]) -> Int? {
    if let count = release["songCount"] as? Int, count > 0 { return count }
    if let number = release["songCount"] as? NSNumber, number.intValue > 0 { return number.intValue }
    if let songs = release["songs"] as? [Any], !songs.isEmpty { return songs.count }
    return nil
}

/// "2026 · Album" or "2025 · EP"; the page already shows the artist.
func artistReleaseSubtitle(_ release: [String: Any], shelf: ArtistReleaseShelf) -> String {
    var parts: [String] = []
    if let year = artistReleaseYear(release) { parts.append(String(year)) }
    parts.append(artistReleaseType(release, shelf: shelf))
    return parts.joined(separator: " · ")
}

/// Search the complete discography by title, artist or year, keeping catalog order.
func filteredArtistReleases(_ releases: [[String: Any]], query: String) -> [[String: Any]] {
    let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !needle.isEmpty else { return releases }
    return releases.filter { release in
        if artistReleaseTitle(release).localizedCaseInsensitiveContains(needle) { return true }
        if let artist = release["artist"] as? String, artist.localizedCaseInsensitiveContains(needle) { return true }
        if let year = artistReleaseYear(release), String(year).contains(needle) { return true }
        return false
    }
}
