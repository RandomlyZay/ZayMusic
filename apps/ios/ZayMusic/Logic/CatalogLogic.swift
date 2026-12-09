import Foundation

struct Track: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var artist: String = ""
    var album: String = ""
    var duration: Double = 0
}
func decodeJSON(_ text: String) -> [String: Any] { (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:] }
func decodeRows(_ text: String) -> [[String: Any]] { (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [[String: Any]] ?? [] }
/// JSONSerialization raises an Objective-C exception for non-JSON values; check before encoding.
func encodeJSON(_ value: Any, sorted: Bool = false) -> String {
    guard JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value, options: sorted ? .sortedKeys : []) else { return "{}" }
    return String(decoding: data, as: UTF8.self)
}

/// A server address that is safe to persist: HTTP(S) with a host and no credentials,
/// query or fragment. Mirrors the shared core's `set_preference` validation.
func validatedServerAddress(_ text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let parts = URLComponents(string: trimmed), let scheme = parts.scheme?.lowercased(),
          ["http", "https"].contains(scheme), let host = parts.host, !host.isEmpty,
          parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else { return nil }
    return trimmed
}

/// JSON `null` arrives as NSNull; treat it, and empty strings, as an absent value.
func present(_ value: Any?) -> Bool {
    guard let value, !(value is NSNull) else { return false }
    if let text = value as? String { return !text.isEmpty }
    return true
}

/// Mixed search rows carry a non-song `browseKind`; only song rows may enter the queue.
func isSongRow(_ row: [String: Any]) -> Bool { (row["browseKind"] as? String).map { $0 == "songs" } ?? true }
func playableRows(_ rows: [[String: Any]]) -> [[String: Any]] { rows.filter(isSongRow) }
/// Server-library songs. YouTube previews must be added to the library before saving or downloading.
func isLibrarySong(_ row: [String: Any]) -> Bool {
    guard isSongRow(row), let id = row["id"] as? String, !id.isEmpty else { return false }
    return !id.hasPrefix("yt:")
}
func downloadableRows(_ rows: [[String: Any]]) -> [[String: Any]] { rows.filter(isLibrarySong) }
/// Rows that play together when one is chosen: the tapped row's section (Home shelves,
/// search groups) or the whole list. Returns the songs and the tapped song's position.
func playbackContext(_ rows: [[String: Any]], sections: [Range<Int>], selected: Int) -> (songs: [[String: Any]], index: Int)? {
    guard rows.indices.contains(selected), isSongRow(rows[selected]) else { return nil }
    let range = sections.first { $0.contains(selected) && $0.upperBound <= rows.count } ?? rows.indices
    let songs = playableRows(Array(rows[range]))
    let index = playableRows(Array(rows[range.lowerBound..<selected])).count
    return (songs, index)
}
/// The collection a tapped row plays from. Home shelves and search results have none, so the
/// core keeps the listener's shuffle; albums always play in order.
func playContextValue(page: String, collection: [String: Any]) -> [String: Any] {
    if page == "Liked Songs" { return ["kind": "liked", "id": "liked", "name": "Liked Songs"] }
    return page == "Collection" ? collection : [:]
}

/// Search chips narrow the core's ranked mixed sections, keeping its order and section titles.
func filterSearch(_ rows: [[String: Any]], sections: [[String: Any]], filter: String) -> (rows: [[String: Any]], sections: [[String: Any]]) {
    guard filter != "all" else { return (rows, sections) }
    func keep(_ row: [String: Any]) -> Bool {
        let kind = row["browseKind"] as? String ?? "songs"
        let preview = (row["id"] as? String)?.hasPrefix("yt:") == true
        switch filter {
        case "songs": return kind == "songs"
        case "albums": return kind == "albums" || kind == "newAlbums"
        case "library": return kind != "newAlbums" && !preview
        default: return true
        }
    }
    var ranges: [(title: String, range: Range<Int>)] = sections.compactMap { section in
        guard let start = section["start"] as? Int, let count = section["count"] as? Int,
              start >= 0, count >= 0, start + count <= rows.count else { return nil }
        return (section["title"] as? String ?? "", start..<(start + count))
    }
    if ranges.isEmpty { ranges = [("", rows.indices)] }
    var kept: [[String: Any]] = []
    var keptSections: [[String: Any]] = []
    for (title, range) in ranges {
        let matches = rows[range].filter(keep)
        guard !matches.isEmpty else { continue }
        if !title.isEmpty { keptSections.append(["title": title, "start": kept.count, "count": matches.count]) }
        kept += matches
    }
    return (kept, keptSections)
}

/// A "Did you mean" query from the core's search extras: text or an artist/title pair.
func searchCorrection(_ value: Any?) -> String {
    if let text = value as? String { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
    guard let pair = value as? [String: Any] else { return "" }
    return [pair["artist"] as? String, pair["title"] as? String].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
}

/// ZayFetch job states grouped as the Jobs filters show them.
func jobBucket(_ status: String) -> String {
    switch status {
    case "queued", "pending", "running", "downloading": return "active"
    case "failed", "cancelled", "error": return "attention"
    default: return "done"
    }
}

/// Settings copy for a YouTube Music connection that blocks imports and new downloads.
func youtubeAttention(_ youtube: [String: Any]) -> String {
    guard !youtube.isEmpty else { return "" }
    if youtube["configured"] as? Bool != true { return "Connect YouTube Music in Settings to import playlists and add new songs." }
    if youtube["verified"] as? Bool != true { return "YouTube Music needs attention. Reconnect it in Settings." }
    return ""
}

/// Offline means the server could not be reached, not that the server rejected the stream.
func isOfflineError(_ error: Error?) -> Bool {
    let offline = [NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorCannotFindHost,
                   NSURLErrorCannotConnectToHost, NSURLErrorTimedOut, NSURLErrorDNSLookupFailed,
                   NSURLErrorInternationalRoamingOff, NSURLErrorDataNotAllowed]
    var next = error.map { $0 as NSError }
    while let current = next {
        if current.domain == NSURLErrorDomain && offline.contains(current.code) { return true }
        next = current.userInfo[NSUnderlyingErrorKey] as? NSError
    }
    return false
}
/// What the player says when an item cannot play. Never includes URLs or raw errors.
func playbackFailureMessage(_ error: Error?, preview: Bool, local: Bool) -> String {
    if local { return "The downloaded file can't be played. Remove the download and download it again." }
    if isOfflineError(error) {
        return preview ? "Previews need a connection to your server." : "This song isn't downloaded. Connect to your server, or download it to play offline."
    }
    return preview ? "This preview couldn't be played. Try again, or add the song to your library." : "This song couldn't be played. Check the connection and try again."
}

/// The library album or artist a song belongs to, as a row `openCollection` accepts. Previews have none.
func albumLink(_ song: [String: Any]) -> [String: Any]? {
    guard isLibrarySong(song), let id = song["albumId"] as? String, !id.isEmpty else { return nil }
    var row: [String: Any] = ["id": id, "name": song["album"] as? String ?? "Album"]
    for key in ["coverArt", "artist"] where present(song[key]) { row[key] = song[key] }
    return row
}
func artistLink(_ song: [String: Any]) -> [String: Any]? {
    guard isLibrarySong(song), let id = song["artistId"] as? String, !id.isEmpty else { return nil }
    return ["id": id, "name": song["artist"] as? String ?? "Artist"]
}

/// Tag edits for the core's `editTags`: blank numbers clear the field, text is trimmed.
func tagEdits(title: String, artist: String, album: String, track: String, year: String, genre: String) -> [String: Any] {
    func text(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
    func number(_ value: String) -> Any { Int(text(value)).flatMap { $0 > 0 ? $0 : nil } ?? NSNull() }
    return ["title": text(title), "artist": text(artist), "album": text(album), "track": number(track), "year": number(year), "genre": text(genre)]
}

func rowTitle(_ row: [String: Any]) -> String {
    row["title"] as? String ?? row["name"] as? String ?? row["value"] as? String ?? "Untitled"
}

func clockText(_ seconds: Double) -> String {
    let total = Int(max(0, seconds.isFinite ? seconds : 0))
    return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60) : String(format: "%d:%02d", total / 60, total % 60)
}


/// Rows retain identity through inserts and removals. Repeated IDs are distinct within their section.
struct CatalogRow: Identifiable {
    struct ID: Hashable {
        let kind: String
        let item: String
        let occurrence: Int
    }

    let id: ID
    let index: Int
    let value: [String: Any]

    static func entries(_ values: [[String: Any]], kind: String = "", startingAt start: Int = 0) -> [CatalogRow] {
        var counts: [[String]: Int] = [:]
        return values.enumerated().map { offset, value in
            let source = catalogRowKind(value, fallback: kind)
            let item = (value["id"] ?? value["videoId"] ?? value["playlistId"] ?? value["value"]) as? String
                ?? [rowTitle(value), value["artist"] as? String ?? "", value["album"] as? String ?? ""].joined(separator: "|")
            let key = [source, item]
            let occurrence = counts[key, default: 0]
            counts[key] = occurrence + 1
            return CatalogRow(id: ID(kind: source, item: item, occurrence: occurrence), index: start + offset, value: value)
        }
    }
}

func catalogRowKind(_ row: [String: Any], fallback: String) -> String {
    if let kind = row["browseKind"] as? String { return kind }
    if ["contexts", "library", ""].contains(fallback) { return row["kind"] as? String ?? fallback }
    return fallback
}

struct CatalogSection: Identifiable {
    struct ID: Hashable {
        let title: String
        let occurrence: Int
    }

    let id: ID
    let range: Range<Int>
    var title: String { id.title }

    static func make(_ sections: [[String: Any]], rowCount: Int) -> [CatalogSection] {
        var counts: [String: Int] = [:]
        let sections: [CatalogSection] = sections.compactMap { section in
            guard let title = section["title"] as? String, let start = section["start"] as? Int,
                  let length = section["count"] as? Int, start >= 0, start <= rowCount,
                  length >= 0, length <= rowCount - start else { return nil }
            let occurrence = counts[title, default: 0]
            counts[title] = occurrence + 1
            return CatalogSection(id: ID(title: title, occurrence: occurrence), range: start..<(start + length))
        }
        return sections.isEmpty ? [CatalogSection(id: ID(title: "", occurrence: 0), range: 0..<rowCount)] : sections
    }
}

func rowSubtitle(_ row: [String: Any], kind: String) -> String {
    let count = row["songCount"] as? Int
    switch kind {
    case "albums", "newAlbums":
        return ["Album", row["artist"] as? String ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    case "artists":
        return "Artist"
    case "playlists":
        return "Playlist" + (count.map { " · \($0) song\($0 == 1 ? "" : "s")" } ?? "")
    case "liked":
        return "Playlist"
    case "genres":
        return count.map { "\($0) song\($0 == 1 ? "" : "s")" } ?? "Genre"
    default:
        let lane = row["queueLane"] as? String
        return [lane == "priority" ? "Next in queue" : lane != nil ? "Main queue" : "", row["artist"] as? String ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
