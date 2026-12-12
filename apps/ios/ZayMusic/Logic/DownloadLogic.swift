import Foundation

/// One song's offline state, as rows, menus and collection toggles show it.
struct DownloadMark: Equatable {
    var state: String
    var progress: Double = 0
    var error: String?
    var m4a = false

    var ready: Bool { state == "ready" }
    var active: Bool { state == "queued" || state == "downloading" }
    var failed: Bool { state == "failed" }
}

/// Parses the core's `downloadStates` reply, keyed by song ID.
func downloadMarks(_ value: [String: Any]) -> [String: DownloadMark] {
    value.compactMapValues { entry in
        guard let entry = entry as? [String: Any], let state = entry["state"] as? String else { return nil }
        return DownloadMark(state: state, progress: (entry["progress"] as? NSNumber)?.doubleValue ?? 0, error: entry["error"] as? String,
                            m4a: entry["m4a"] as? Bool ?? false)
    }
}

enum CollectionDownload: Equatable {
    case none
    case active(Double)
    case ready
}

/// A collection is downloaded only when all its library songs are; previews can't be downloaded.
func collectionDownload(_ songs: [[String: Any]], marks: [String: DownloadMark]) -> CollectionDownload {
    let ids = Set(downloadableRows(songs).compactMap { $0["id"] as? String })
    guard !ids.isEmpty else { return .none }
    let found = ids.compactMap { marks[$0] }
    if found.count == ids.count && found.allSatisfy(\.ready) { return .ready }
    guard found.contains(where: \.active) else { return .none }
    let done = found.reduce(0.0) { $0 + ($1.ready ? 1 : $1.active ? min(1, max(0, $1.progress)) : 0) }
    return .active(done / Double(ids.count))
}

/// Whether the queue was started from this collection, so its Play button can show Pause.
func samePlayContext(_ lhs: [String: Any], _ rhs: [String: Any]) -> Bool {
    guard let kind = lhs["kind"] as? String, let id = lhs["id"] as? String, !id.isEmpty else { return false }
    return kind == rhs["kind"] as? String && id == rhs["id"] as? String
}
