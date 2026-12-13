import Foundation

/// The chips that narrow a search. Two of them run the search again on a narrower core
/// page; the rest keep only some of the mixed rows the omnibar already returned.
enum SearchChip: String, CaseIterable {
    case all, songs, albums, artists, library, youtube

    var title: String {
        switch self {
        case .all: return "All"
        case .songs: return "Songs"
        case .albums: return "Albums"
        case .artists: return "Artists"
        case .library: return "In my library"
        case .youtube: return "From YouTube"
        }
    }

    /// The core page behind the chip. "Search" is the library alone, "New music" only what
    /// the server can fetch from YouTube, and everything else is the mixed omnibar.
    var page: String {
        switch self {
        case .library: return "Search"
        case .youtube: return "New music"
        case .all, .songs, .albums, .artists: return "Omnibar"
        }
    }

    /// True when the chip only hides rows the current page already has, so switching is instant.
    var narrowsResults: Bool {
        switch self {
        case .songs, .albums, .artists: return true
        case .all, .library, .youtube: return false
        }
    }
}

/// Preserve library-first deduplication even if online results arrive first.
/// Online spelling suggestions and metadata belong to this query alone.
struct SearchProgress {
    private var library: [String: Any]?
    private(set) var online: [String: Any]?

    mutating func receive(_ value: [String: Any], local: Bool) {
        if local { library = value } else { online = value }
    }

    func snapshot(query: String) -> [String: Any] {
        let saved = library?["rows"] as? [[String: Any]] ?? []
        let other = online?["rows"] as? [[String: Any]] ?? []
        let ranked = musicResults(saved + other, query: query)
        var extra = online?["extra"] as? [String: Any] ?? [:]
        extra["sections"] = ranked.sections
        return ["rows": ranked.rows, "extra": extra, "offline": online?["offline"] as? Bool ?? false]
    }
}

/// A pasted YouTube address is resolved by the core into its tracks instead of being
/// searched as text. Mirrors the core's own link detection closely enough to choose the
/// right screen: a scheme, a YouTube host, and something for it to point at.
func isYouTubeLink(_ text: String) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.contains(" ") else { return false }
    let candidate = trimmed.lowercased().hasPrefix("http") ? trimmed : "https://\(trimmed)"
    guard let parts = URLComponents(string: candidate), var host = parts.host?.lowercased() else { return false }
    for prefix in ["www.", "m.", "music."] where host.hasPrefix(prefix) {
        host = String(host.dropFirst(prefix.count))
        break
    }
    guard host == "youtube.com" || host == "youtu.be" else { return false }
    if host == "youtu.be" { return parts.path.count > 1 }
    let identifiers = ["v", "list"]
    if (parts.queryItems ?? []).contains(where: { identifiers.contains($0.name) && !($0.value ?? "").isEmpty }) {
        return true
    }
    let path = parts.path.lowercased()
    return path.hasPrefix("/shorts/") || path.hasPrefix("/live/") || path.hasPrefix("/browse/")
}

/// The last ten searches typed on this iPhone. Newest first, one entry per term.
struct RecentSearches: Equatable {
    static let limit = 10
    static let maximumLength = 120

    private(set) var terms: [String]

    init(_ stored: [String] = []) {
        terms = []
        // Stored terms are already newest first, so keep their order and their spelling.
        for term in stored {
            guard let term = Self.cleaned(term),
                  !terms.contains(where: { $0.caseInsensitiveCompare(term) == .orderedSame }) else { continue }
            terms.append(term)
            if terms.count == Self.limit { break }
        }
    }

    var isEmpty: Bool { terms.isEmpty }

    /// Only what someone would recognise as a search: not blank, not a link, and nothing
    /// enormous pasted by mistake.
    static func cleaned(_ text: String) -> String? {
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, term.count <= maximumLength, !isYouTubeLink(term) else { return nil }
        return term
    }

    mutating func record(_ text: String) {
        insert(Self.cleaned(text))
    }

    mutating func remove(_ term: String) {
        terms.removeAll { $0.caseInsensitiveCompare(term) == .orderedSame }
    }

    mutating func clear() { terms = [] }

    /// Repeating a term moves it back to the front instead of listing it twice.
    private mutating func insert(_ term: String?) {
        guard let term else { return }
        terms.removeAll { $0.caseInsensitiveCompare(term) == .orderedSame }
        terms.insert(term, at: 0)
        if terms.count > Self.limit { terms.removeLast(terms.count - Self.limit) }
    }
}

/// Recent searches live on the phone only: the server never learns what was searched.
enum RecentSearchStore {
    static let key = "recentSearches"

    static func load(_ defaults: UserDefaults = .standard) -> RecentSearches {
        RecentSearches(defaults.stringArray(forKey: key) ?? [])
    }

    static func save(_ searches: RecentSearches, to defaults: UserDefaults = .standard) {
        defaults.set(searches.terms, forKey: key)
    }
}

/// Merge sources once per response. Keep provider order within each relevance tier.
/// A close-duration library match wins over the same recording from search.
func musicResults(_ input: [[String: Any]], query: String) -> (rows: [[String: Any]], sections: [[String: Any]]) {
    typealias Row = [String: Any]
    func normalized(_ value: Any?) -> String {
        let text = (value as? String ?? "").folding(options: [.caseInsensitive, .diacriticInsensitive],
                                                      locale: Locale(identifier: "en_US_POSIX"))
        return text.split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }
    let term = normalized(query)
    var saved: [String: [Double]] = [:]
    var songs = [[Row]](repeating: [], count: 3)
    var albums: [Row] = []
    var artists: [Row] = []
    for row in input {
        switch row["browseKind"] as? String {
        case "albums", "newAlbums": albums.append(row)
        case "artists": artists.append(row)
        default:
            guard isSongRow(row) else { continue }
            let title = normalized(row["title"])
            let artist = normalized(row["artist"])
            let key = artist + " " + title
            let length = (row["duration"] as? NSNumber)?.doubleValue ?? 0
            if isLibrarySong(row) {
                saved[key, default: []].append(length)
            } else if length > 0 && !artist.isEmpty && !title.isEmpty,
                      saved[key]?.contains(where: { $0 > 0 && abs($0 - length) <= 2 }) == true {
                continue
            }
            let exact = title == term || key == term || title + " " + artist == term
            let prefix = title.hasPrefix(term) || key.hasPrefix(term)
            songs[exact ? 0 : prefix ? 1 : 2].append(row)
        }
    }
    var rows: [Row] = []
    var sections: [Row] = []
    func append(_ title: String, _ group: [Row]) {
        guard !group.isEmpty else { return }
        sections.append(["title": title, "start": rows.count, "count": group.count])
        rows += group
    }
    let matches = songs.flatMap { $0 }
    let split = albums.isEmpty && artists.isEmpty ? matches.count : min(matches.count, 5)
    append("Songs", Array(matches.prefix(split)))
    append("Albums", albums)
    append("Artists", artists)
    append("More songs", Array(matches.dropFirst(split)))
    return (rows, sections)
}

/// Feature the first ranked row once, retaining the original indices for every action.
/// A resolved album or playlist keeps its track order and has its own header.
func searchSections(_ sections: [[String: Any]], rowCount: Int, highlightFirst: Bool) -> [CatalogSection] {
    let groups = CatalogSection.make(sections, rowCount: rowCount)
    guard highlightFirst, rowCount > 0 else { return groups }
    let top = CatalogSection(id: .init(title: "Top result", occurrence: 0), range: 0..<1)
    return [top] + groups.compactMap { group in
        let range = group.range.clamped(to: 1..<rowCount)
        return range.isEmpty ? nil : CatalogSection(id: group.id, range: range)
    }
}


/// The bounded set of preview streams worth warming for a screen: the first
/// distinct `yt:` song IDs in order (at most `limit`, default two), skipping
/// library songs, non-song rows, bare `yt:` and duplicates. Callers make one
/// warm request for this set instead of one per row or section.
private func cappedPreviewIDs<S: Sequence>(_ ids: S, limit: Int) -> [String] where S.Element == String {
    guard limit > 0 else { return [] }
    var result: [String] = []
    for id in ids where id.hasPrefix("yt:") && id.count > 3 {
        guard !result.contains(id) else { continue }
        result.append(id)
        if result.count == limit { break }
    }
    return result
}

func previewWarmIDs(_ ids: [String], limit: Int = 2) -> [String] {
    cappedPreviewIDs(ids, limit: limit)
}

func previewWarmIDs(_ rows: [[String: Any]], limit: Int = 2) -> [String] {
    cappedPreviewIDs(rows.lazy.filter(isSongRow).compactMap { $0["id"] as? String }, limit: limit)
}

/// A saved top result can start locally. Warm the first stream in view instead.
func firstPreviewID(_ rows: [[String: Any]]) -> String? {
    previewWarmIDs(rows, limit: 1).first
}
