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
    private(set) var orderPending = false

    mutating func receive(_ value: [String: Any], local: Bool) {
        if local { library = value; return }
        orderPending = (value["extra"] as? [String: Any])?["searchOrderPending"] as? Bool == true
        // A provisional Songs tab shouldn't displace the last complete order.
        if !orderPending || online == nil { online = value }
    }

    /// Collect a late mixed result once. Keep the visible rows if the provider
    /// is still unavailable, and never repeat a complete or legacy response.
    mutating func finishOrder(query: String, read: () -> String?) -> [String: Any]? {
        guard orderPending else { return nil }
        orderPending = false
        guard let text = read() else { return nil }
        let page = decodeJSON(text)
        guard let rows = page["rows"] as? [[String: Any]], !rows.isEmpty,
              (page["extra"] as? [String: Any])?["searchOrderPending"] as? Bool != true,
              page["offline"] as? Bool != true else { return nil }
        online = page
        return snapshot(query: query)
    }

    /// A saved page can arrive after the provider response on a warm server.
    /// Never let that older order replace live results, even an empty result.
    mutating func receiveCached(_ value: [String: Any]) -> Bool {
        guard online == nil || orderPending, let rows = value["rows"] as? [[String: Any]], !rows.isEmpty else { return false }
        online = value
        return true
    }

    /// A library edit should replace saved matches in place without briefly
    /// hiding the artist and album results or repeating the provider search.
    static func refreshLibrary(query: String, cached: String?, library: () -> String?) -> [String: Any]? {
        guard let cached else { return nil }
        let page = decodeJSON(cached)
        guard page["rows"] is [[String: Any]], let local = library() else { return nil }
        var results = SearchProgress()
        results.receive(page, local: false)
        results.receive(decodeJSON(local), local: true)
        return results.snapshot(query: query)
    }

    func snapshot(query: String) -> [String: Any] {
        let saved = library?["rows"] as? [[String: Any]] ?? []
        let other = online?["rows"] as? [[String: Any]] ?? []
        let ranked = musicResults(saved + other, query: query)
        var extra = online?["extra"] as? [String: Any] ?? [:]
        extra["sections"] = ranked.sections
        return ["rows": ranked.rows, "extra": extra, "offline": (online ?? library)?["offline"] as? Bool ?? false]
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

/// Library rows arrive first in this array. When the same recording or followed
/// artist comes back from YouTube Music, use its position for the saved row.
func musicResults(_ input: [[String: Any]], query: String) -> (rows: [[String: Any]], sections: [[String: Any]]) {
    typealias Row = [String: Any]
    enum Group: String { case songs = "Songs", albums = "Albums", artists = "Artists" }
    struct Hit {
        var row: Row
        let group: Group
        var rank: Int?
        let relevance: Int
    }
    func normalized(_ value: Any?) -> String {
        let text = (value as? String ?? "").folding(options: [.caseInsensitive, .diacriticInsensitive],
                                                      locale: Locale(identifier: "en_US_POSIX"))
        return text.split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }
    let term = normalized(query)
    var saved: [[String]: [(index: Int, length: Double)]] = [:]
    // A saved recording's embedded source proves the exact upload; rows without
    // one still fall back to title, artist and duration.
    var savedVideos: [String: Int] = [:]
    var artists: [String: Int] = [:]
    var hits: [Hit] = []
    for row in input {
        let title = normalized(rowTitle(row))
        let artist = normalized(row["artist"])
        let rank = (row["searchRank"] as? Int).flatMap { $0 >= 0 ? $0 : nil }
        let group: Group
        var duplicate: Int?
        switch row["browseKind"] as? String {
        case "albums", "newAlbums": group = .albums
        case "artists":
            group = .artists
            if let id = row["id"] as? String, !id.isEmpty {
                duplicate = artists[id]
                if duplicate == nil { artists[id] = hits.count }
            }
        default:
            guard isSongRow(row) else { continue }
            group = .songs
            let length = (row["duration"] as? NSNumber)?.doubleValue ?? 0
            if isLibrarySong(row) {
                if let video = row["sourceVideoId"] as? String, isYouTubeVideoID(video) {
                    let id = "yt:\(video)"
                    if savedVideos[id] == nil { savedVideos[id] = hits.count }
                } else if length > 0 && !artist.isEmpty && !title.isEmpty {
                    saved[[artist, title], default: []].append((hits.count, length))
                }
            } else if let id = row["id"] as? String, let index = savedVideos[id] {
                duplicate = index
            } else if length > 0 && !artist.isEmpty && !title.isEmpty {
                duplicate = saved[[artist, title]]?.first { abs($0.length - length) <= 2 }?.index
            }
        }
        if let index = duplicate {
            if let rank { hits[index].rank = min(hits[index].rank ?? rank, rank) }
            if group == .artists, !present(hits[index].row["artworkUrl"]) {
                hits[index].row["artworkUrl"] = row["artworkUrl"]
            }
            continue
        }
        let byArtist = artist + " " + title
        let relevance: Int
        if group == .albums && row["pinned"] as? Bool == true { relevance = 0 }
        else if title == term || byArtist == term || title + " " + artist == term { relevance = 1 }
        else if title.hasPrefix(term) { relevance = 2 }
        else if byArtist.hasPrefix(term) { relevance = 3 }
        else { relevance = 4 }
        hits.append(Hit(row: row, group: group, rank: rank, relevance: relevance))
    }

    var rows: [Row] = []
    var sections: [Row] = []
    func append(_ title: String, _ group: [Hit]) {
        guard !group.isEmpty else { return }
        sections.append(["title": title, "start": rows.count, "count": group.count])
        rows += group.map(\.row)
    }
    // Keep the unfiltered result order intact, even when it crosses types.
    // Extra matches and offline results retain their familiar section headings.
    let mixed = hits.filter { $0.rank != nil }.sorted { ($0.rank ?? 0) < ($1.rank ?? 0) }
    append("", mixed)
    let remaining = hits.filter { $0.rank == nil }.sorted { $0.relevance < $1.relevance }
    let groups = Dictionary(grouping: remaining, by: \.group)
    var shown = Set<Group>()
    for hit in remaining where shown.insert(hit.group).inserted {
        append(hit.group.rawValue, groups[hit.group] ?? [])
    }
    return (rows, sections)
}

/// A video and the album recording can share a title, artist and even duration.
/// Use the provider's source, never the artwork or a guess based on the title.
struct SearchTrackDetails {
    let credits: String
    let source: String
    let duration: String?
    let explicit: Bool

    init(song: [String: Any]) {
        let candidate = song["candidate"] as? [String: Any]
        credits = [tagText(song["artist"]), tagText(song["album"])]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        if isLibrarySong(song) {
            source = "Library song"
        } else {
            switch candidate?["source"] as? String {
            case "youtube": source = "YouTube video"
            case "ytmusic": source = "YouTube Music song"
            default: source = "Song"
            }
        }
        let seconds = (song["duration"] as? NSNumber)?.doubleValue ?? 0
        duration = seconds >= 1 && seconds < Double(Int.max) ? clockText(seconds) : nil
        explicit = candidate?["explicit"] as? Bool == true || song["explicitStatus"] as? String == "explicit"
    }

    var summary: String { [source, duration].compactMap { $0 }.joined(separator: " · ") }

    func accessibilityLabel(title: String) -> String {
        [title, source, credits, explicit ? "Explicit" : "", duration ?? ""]
            .filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

/// Feature the first ranked row once, retaining the original indices for every action.
/// A resolved album or playlist keeps its track order and has its own header.
func searchSections(_ sections: [[String: Any]], rowCount: Int, highlightFirst: Bool) -> [CatalogSection] {
    let groups = CatalogSection.make(sections, rowCount: rowCount)
    guard highlightFirst, rowCount > 0 else { return groups }
    let top = CatalogSection(id: .init(title: "Top result", occurrence: 0), range: 0..<1)
    return [top] + groups.compactMap { group in
        let range = group.range.clamped(to: 1..<rowCount)
        guard !range.isEmpty else { return nil }
        let title = group.title.isEmpty ? "More results" : group.title
        return CatalogSection(id: .init(title: title, occurrence: group.id.occurrence), range: range)
    }
}

/// The server has two speculative workers. Stop scanning as soon as both
/// have a distinct song, even when the source is a large playlist.
func previewWarmIDs(_ rows: some Sequence<[String: Any]>) -> [String] {
    var ids: [String] = []
    for row in rows {
        guard let id = row["id"] as? String, id.hasPrefix("yt:"), id.count > 3,
              !ids.contains(id), isSongRow(row) else { continue }
        ids.append(id)
        if ids.count == 2 { break }
    }
    return ids
}
