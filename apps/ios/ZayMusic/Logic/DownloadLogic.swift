import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A user pause survives background wakes and relaunches, independently of playback.
enum DownloadPause {
    private static let key = "downloads.paused"

    static func load(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: key)
    }

    static func save(_ paused: Bool, to defaults: UserDefaults = .standard) {
        defaults.set(paused, forKey: key)
    }

    enum Action { case suspend, resume, none }

    /// Repeated suspension can require multiple resumes. Only change a live task
    /// when its state differs from the current preference.
    static func action(for state: URLSessionTask.State, paused: Bool) -> Action {
        switch (state, paused) {
        case (.running, true): return .suspend
        case (.suspended, false): return .resume
        default: return .none
        }
    }
}

/// One song's offline state, as rows, menus and collection toggles show it.
struct DownloadMark: Equatable {
    var state: String
    var progress: Double = 0
    var error: String?
    var m4a = false
    var mp4 = false
    var retained = false

    /// Playable offline: either the current file or an old copy kept during a
    /// replacement. Active and failed still describe the replacement itself.
    var ready: Bool { state == "ready" || retained }
    var playable: Bool { ready }
    var active: Bool { state == "queued" || state == "downloading" }
    var failed: Bool { state == "failed" }
    /// A finished download in the phone's current format, without pending work.
    var settled: Bool { state == "ready" && !retained }
}

/// Parses the core's `downloadStates` reply, keyed by song ID.
func downloadMarks(_ value: [String: Any]) -> [String: DownloadMark] {
    value.compactMapValues { entry in
        guard let entry = entry as? [String: Any], let state = entry["state"] as? String else { return nil }
        return DownloadMark(state: state, progress: (entry["progress"] as? NSNumber)?.doubleValue ?? 0, error: entry["error"] as? String,
                            m4a: entry["m4a"] as? Bool ?? false,
                            mp4: entry["mp4"] as? Bool ?? false,
                            retained: entry["retained"] as? Bool ?? false)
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
