import Foundation

/// How the ready downloads are ordered. "Recently downloaded" keeps the core's newest-first order.
enum DownloadSort: String, CaseIterable, Identifiable {
    case recent, title, artist, album

    var id: String { rawValue }

    var title: String {
        switch self {
        case .recent: return "Recently downloaded"
        case .title: return "Title"
        case .artist: return "Artist"
        case .album: return "Album"
        }
    }
}

/// One song on the Downloads screen: the core's download record plus its live state.
struct DownloadEntry {
    let song: [String: Any]
    let download: [String: Any]

    var id: String { song["id"] as? String ?? "" }
    var state: String { download["state"] as? String ?? "" }
    var progress: Double { (download["progress"] as? NSNumber)?.doubleValue ?? 0 }
    var error: String? { download["error"] as? String }
    var ready: Bool { state == "ready" }
    var failed: Bool { state == "failed" }
    var active: Bool { state == "queued" || state == "downloading" }

    /// The song as a row with its download record, for the shared SongRow and SongMenu.
    var row: [String: Any] {
        var value = song
        value["download"] = download
        return value
    }
}

/// The three sections the screen shows, in that order. Cancelled and unknown rows stay hidden.
struct DownloadGroups {
    var active: [DownloadEntry] = []
    var failed: [DownloadEntry] = []
    var ready: [DownloadEntry] = []

    var isEmpty: Bool { active.isEmpty && failed.isEmpty && ready.isEmpty }
}

/// Rows from the core's `downloads()` reply. A live mark wins over the row's stored copy,
/// so the screen never shows an older state than the catalog.
func downloadEntries(_ rows: [[String: Any]], marks: [String: DownloadMark]) -> [DownloadEntry] {
    rows.compactMap { row in
        guard let song = row["song"] as? [String: Any], let id = song["id"] as? String, !id.isEmpty else { return nil }
        let stored = row["download"] as? [String: Any] ?? row
        var record = stored
        if let mark = marks[id] {
            record["state"] = mark.state
            record["progress"] = mark.progress
            record["error"] = mark.error ?? NSNull()
        } else if record["state"] == nil {
            record["state"] = ""
        }
        return DownloadEntry(song: song, download: record)
    }
}

func groupDownloads(_ entries: [DownloadEntry]) -> DownloadGroups {
    DownloadGroups(active: entries.filter(\.active), failed: entries.filter(\.failed), ready: entries.filter(\.ready))
}

/// Search, then sort, the ready downloads that the list shows.
func arrangeReadyDownloads(_ ready: [DownloadEntry], query: String, sort: DownloadSort) -> [DownloadEntry] {
    sortDownloadEntries(searchDownloadEntries(ready, query: query), by: sort)
}

func searchDownloadEntries(_ entries: [DownloadEntry], query: String) -> [DownloadEntry] {
    let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return entries }
    let needle = text.folded
    return entries.filter { entry in
        [rowTitle(entry.song), entry.song["artist"] as? String ?? "", entry.song["album"] as? String ?? ""]
            .contains { $0.folded.contains(needle) }
    }
}

/// Case-insensitive and stable: equal keys keep the newest-first order the core returned.
func sortDownloadEntries(_ entries: [DownloadEntry], by sort: DownloadSort) -> [DownloadEntry] {
    guard sort != .recent else { return entries }
    return entries.enumerated().sorted { lhs, rhs in
        let left = downloadSortKeys(lhs.element, sort: sort)
        let right = downloadSortKeys(rhs.element, sort: sort)
        for index in left.indices where left[index] != right[index] {
            return left[index] < right[index]
        }
        return lhs.offset < rhs.offset
    }.map(\.element)
}

private func downloadSortKeys(_ entry: DownloadEntry, sort: DownloadSort) -> [String] {
    let title = rowTitle(entry.song).folded
    let artist = (entry.song["artist"] as? String ?? "").folded
    let album = (entry.song["album"] as? String ?? "").folded
    switch sort {
    case .recent: return []
    case .title: return [title, artist, album]
    case .artist: return [artist, title, album]
    case .album: return [album, title, artist]
    }
}

private extension String {
    var folded: String { trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
}

/// The core stores short technical reasons; the screen says what happened in plain words.
func plainDownloadError(_ message: String?) -> String {
    guard let message else { return "The download didn't finish. Try again." }
    let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return "The download didn't finish. Try again." }
    if text.contains("rejected") { return "The server couldn't send this song. Try again." }
    if text.contains("store") || text.contains("space") { return "Not enough space on this iPhone." }
    if text.contains("interrupted") { return "The download stopped before it finished. Try again." }
    if text.contains("connection") || text.contains("connect") { return "Couldn't connect to your server. Check your connection and try again." }
    return "The download didn't finish. Try again."
}

/// The line under a song that is still on its way. Never says "failed" while waiting.
func downloadStatusText(progress: Double, waiting: Bool) -> String {
    if waiting { return "Waiting for Wi-Fi" }
    let value = progress.isFinite ? min(max(progress, 0), 1) : 0
    guard value > 0 else { return "Waiting to download" }
    return "Downloading · \(max(1, Int((value * 100).rounded())))%"
}

/// A Wi-Fi-only preference meets a cellular (or absent) connection, so transfers wait.
func downloadWaitsForWiFi(cellularAllowed: Bool, pathIsCellular: Bool, pathSatisfied: Bool) -> Bool {
    !cellularAllowed && (!pathSatisfied || pathIsCellular)
}

/// "1.2 GB used · 48 GB free on this iPhone".
func downloadStorageSummary(used: UInt64, free: UInt64) -> String {
    let usedText = ByteCountFormatter.string(fromByteCount: Int64(used), countStyle: .file)
    let freeText = ByteCountFormatter.string(fromByteCount: Int64(free), countStyle: .file)
    return "\(usedText) used · \(freeText) free on this iPhone"
}

/// How much of the phone's free-plus-downloaded space the downloads take, for the thin bar.
func downloadCapacityFraction(used: UInt64, free: UInt64) -> Double {
    let total = Double(used) + Double(free)
    guard total > 0 else { return 0 }
    return min(1, max(0, Double(used) / total))
}
