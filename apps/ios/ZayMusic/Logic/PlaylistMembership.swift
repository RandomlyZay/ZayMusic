import Foundation

/// Tracks a playlist's confirmed membership and the latest intent while a save is in flight.
struct PlaylistMembership: Equatable {
    enum Mark: Equatable { case none, some, all }
    enum Edit: Equatable { case add, remove }
    enum DownloadResult: Equatable { case waiting, arrived, failed }
    enum Result: Equatable {
        case added(count: Int, queued: Int)
        case removed(count: Int)
        case failed
    }

    private(set) var selectionCount: Int
    private var confirmedCount: Int
    private var confirmedContains: Int
    private(set) var awaitingDownload: Bool
    private(set) var saving: Edit?
    private var nextEdit: Edit?

    init(selectionCount: Int, songCount: Int, contains: Int, awaitingDownload: Bool = false) {
        self.selectionCount = selectionCount
        confirmedCount = max(0, songCount)
        confirmedContains = min(selectionCount, max(0, contains))
        self.awaitingDownload = awaitingDownload && confirmedContains < selectionCount
    }

    var mark: Mark {
        switch nextEdit ?? saving {
        case .add: return .all
        case .remove: return .none
        case nil:
            if awaitingDownload { return .all }
            if confirmedContains == 0 { return .none }
            return confirmedContains == selectionCount ? .all : .some
        }
    }

    var songCount: Int {
        switch nextEdit ?? saving {
        case .add: return confirmedCount + selectionCount - confirmedContains
        case .remove: return max(0, confirmedCount - confirmedContains)
        case nil: return confirmedCount + (awaitingDownload ? selectionCount - confirmedContains : 0)
        }
    }

    var requestedEdit: Edit { mark == .all ? .remove : .add }

    func pendingPreview(needsDownload: Bool) -> Bool {
        awaitingDownload || (needsDownload && saving == .add)
    }

    func blocksEditing(needsDownload: Bool) -> Bool {
        selectionCount != 1 && pendingPreview(needsDownload: needsDownload)
    }

    /// A tap can retract an unsent write without disturbing an earlier
    /// request that already reached the server.
    mutating func cancelUnsent(_ edit: Edit) {
        if nextEdit == edit { nextEdit = nil }
        else if saving == edit { saving = nil }
    }

    mutating func request(_ edit: Edit, needsDownload: Bool = false) -> Edit? {
        guard selectionCount > 0, !blocksEditing(needsDownload: needsDownload) else { return nil }
        if saving != nil {
            nextEdit = edit
            return nil
        }
        return start(edit)
    }

    /// Returns the next write, if a newer tap still needs to be applied to the confirmed state.
    mutating func finish(_ result: Result) -> Edit? {
        guard saving != nil else { return nil }
        switch result {
        case .added(let count, let queued):
            confirmedContains = max(0, selectionCount - queued)
            confirmedCount = max(confirmedContains, confirmedCount + count)
            awaitingDownload = queued > 0
        case .removed(let count):
            confirmedContains = 0
            if !awaitingDownload { confirmedCount = max(0, confirmedCount - count) }
            awaitingDownload = false
        case .failed:
            break
        }
        saving = nil
        let edit = nextEdit
        nextEdit = nil
        guard let edit else { return nil }
        return start(edit)
    }

    /// An online membership refresh confirms that queued songs have reached this playlist.
    mutating func refresh(selectionCount: Int, songCount: Int, contains: Int, download: DownloadResult = .waiting) {
        guard saving == nil else { return }
        self = Self(selectionCount: selectionCount, songCount: songCount, contains: contains,
                    awaitingDownload: awaitingDownload && download == .waiting)
    }

    private mutating func start(_ edit: Edit) -> Edit? {
        if awaitingDownload {
            guard selectionCount == 1, edit == .remove else { return nil }
            saving = .remove
            return .remove
        }
        switch edit {
        case .add where confirmedContains == selectionCount, .remove where confirmedContains == 0:
            return nil
        default:
            saving = edit
            return edit
        }
    }
}

/// Only the selected recordings are exchanged. A finished job alone cannot
/// confirm that its song has reached the requested label.
struct LabelMembershipRead {
    let playlists: [[String: Any]]
    let savedAlbumIDs: Set<String>
    let resolved: [String: String]
    private let failed: Set<String>

    enum PreviewRemoval: Equatable { case waiting, unnecessary, remove(String) }

    /// A finished download can still be waiting to join the requested label.
    /// Never detach a preview ID, another recording, or a different label.
    func removal(of previewID: String, from playlistID: String) -> PreviewRemoval {
        guard let row = playlists.first(where: { $0["id"] as? String == playlistID }) else { return .unnecessary }
        switch downloadResult(for: [previewID], in: row) {
        case .waiting: return .waiting
        case .failed: return .unnecessary
        case .arrived:
            guard let id = resolved[previewID], !id.isEmpty, !id.hasPrefix("yt:") else { return .waiting }
            return .remove(id)
        }
    }

    static func request(_ songs: [[String: Any]]) -> [String: Any] {
        var previews: [String: [String: String]] = [:]
        for song in songs {
            guard let id = song["id"] as? String, id.hasPrefix("yt:") else { continue }
            previews[id] = ["title": song["title"] as? String ?? "", "artist": song["artist"] as? String ?? ""]
        }
        return ["songIds": songs.compactMap { $0["id"] as? String }, "previews": previews]
    }

    init?(_ value: [String: Any], previous: [String: String]) {
        guard let rows = value["playlists"] as? [[String: Any]],
              let albums = value["savedAlbumIds"] as? [String],
              rows.allSatisfy({ $0["id"] is String && $0["matchedIds"] is [String] }) else { return nil }
        playlists = rows.map { row in
            var summary = row
            summary["contains"] = Set(row["matchedIds"] as? [String] ?? []).count
            return summary
        }
        savedAlbumIDs = Set(albums)
        resolved = previous.merging(value["resolvedPreviews"] as? [String: String] ?? [:]) { _, new in new }
        failed = Set(value["failedPreviews"] as? [String] ?? [])
    }

    func downloadResult(for previews: Set<String>, in row: [String: Any]) -> PlaylistMembership.DownloadResult {
        let ids = previews.compactMap { resolved[$0] }
        if ids.count == previews.count, let matched = row["matchedIds"] as? [String],
           OfflineLibrary.downloadArrived(matchedIDs: matched, requiredIDs: Set(ids)) { return .arrived }
        return previews.isDisjoint(with: failed) ? .waiting : .failed
    }
}
