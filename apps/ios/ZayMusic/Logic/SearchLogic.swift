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
