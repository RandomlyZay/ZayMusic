import Combine
import Foundation

/// Every song's offline state. Rows and toggles read it instead of the row's own, possibly old, copy.
@MainActor final class DownloadStates: ObservableObject {
    @Published private(set) var marks: [String: DownloadMark] = [:]
    private var reading = false
    private var again = false
    private var latest: NativeCore?

    /// Overlapping events are folded into one more read, so the last state always lands.
    func refresh(_ core: NativeCore?) {
        latest = core
        guard let core else { return }
        guard !reading else { again = true; return }
        reading = true
        Task {
            let marks = await Task.detached { (try? core.downloadStates(songIdsJson: "[]")).map { downloadMarks(decodeJSON($0)) } }.value
            // A server switch can land mid-read; the old server's marks are dropped.
            if let marks, latest === core, marks != self.marks { self.marks = marks }
            reading = false
            if again { again = false; refresh(latest) }
        }
    }

    func mark(_ song: [String: Any]) -> DownloadMark? { (song["id"] as? String).flatMap { marks[$0] } }

    /// Another server's marks never belong to the new one, so they are dropped before it loads.
    func reset() { marks = [:]; latest = nil }
}

/// The core calls this on whichever thread made the change. Bursts reach the main actor as one event.
final class CoreEvents: CoreObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: Set<String> = []
    private let deliver: @MainActor (String) -> Void

    init(deliver: @escaping @MainActor (String) -> Void) { self.deliver = deliver }

    func changed(topic: String) {
        lock.lock()
        let first = pending.isEmpty
        pending.insert(topic)
        lock.unlock()
        guard first else { return }
        Task { @MainActor in
            for topic in self.drain() { self.deliver(topic) }
        }
    }

    private func drain() -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        let topics = pending
        pending = []
        return topics
    }
}

extension Music {
    /// Playlist and library edits already announce themselves with the item they changed.
    func observeCore() {
        core?.setObserver(observer: CoreEvents { [weak self] topic in
            switch topic {
            case "queue": self?.changes.send(.queue)
            case "connection": self?.changes.send(.management)
            default: break
            }
        })
    }

    func isPlayingFrom(_ context: [String: Any]) -> Bool { samePlayContext(playContext, context) }

    /// All songs of a playlist, album, artist or Liked Songs, for actions on the whole collection.
    func collectionSongs(_ kind: String, id: String) async throws -> [[String: Any]] {
        guard let core else { throw CocoaError(.fileNoSuchFile) }
        return try await Task.detached {
            switch kind {
            case "artists": return decodeRows(try core.artistSongs(id: id))
            case "liked": return playableRows(decodeJSON(try core.browse(page: "Liked Songs", query: ""))["rows"] as? [[String: Any]] ?? [])
            default: return playableRows(decodeJSON(try core.openCollection(kind: kind, id: id))["rows"] as? [[String: Any]] ?? [])
            }
        }.value
    }

    /// `last` puts the songs at the end of "Next in queue", which is what "Add to queue" means everywhere.
    /// A label or Liked Songs `context` makes the core add them shuffled, as they play.
    /// `mix` shuffles them in with everything already in "Next in queue" instead.
    func enqueue(_ songs: [[String: Any]], last: Bool, showCount: Bool = false,
                 context: [String: Any]? = nil, mix: Bool = false) {
        let songs = playableRows(songs)
        guard !songs.isEmpty else { toasts.show("Nothing to add", style: .info); return }
        var request: [String: Any] = ["op": mix ? "shuffleIn" : last ? "playLast" : "playNext", "songs": songs]
        if let context { request["context"] = context }
        guard !command(request).isEmpty else { return }
        if showCount || songs.count > 1 {
            let count = "\(songs.count) song\(songs.count == 1 ? "" : "s")"
            toasts.show(mix ? "\(count) shuffled into queue" : last ? "\(count) added to queue" : "\(count) playing next",
                        style: .success)
        } else {
            toasts.show(last ? "Added to queue" : "Playing next", style: .success)
        }
    }

    func enqueueCollection(_ kind: String, row: [String: Any], last: Bool, mix: Bool = false) {
        guard let id = row["id"] as? String, !id.isEmpty else { return }
        Task {
            do { enqueue(try await collectionSongs(kind, id: id), last: last, showCount: true, context: row, mix: mix) }
            catch { toasts.show("Could not load \(rowTitle(row)). Check the connection and retry.", style: .error) }
        }
    }
}
