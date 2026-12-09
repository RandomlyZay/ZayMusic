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
        if awaitingDownload { return .all }
        switch nextEdit ?? saving {
        case .add: return .all
        case .remove: return .none
        case nil:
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

    func blocksEditing(needsDownload: Bool) -> Bool {
        awaitingDownload || (needsDownload && saving == .add)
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
            confirmedCount = max(0, confirmedCount - count)
        case .failed:
            break
        }
        saving = nil
        let edit = nextEdit
        nextEdit = nil
        guard !awaitingDownload, let edit else { return nil }
        return start(edit)
    }

    /// An online membership refresh confirms that queued songs have reached this playlist.
    mutating func refresh(selectionCount: Int, songCount: Int, contains: Int, download: DownloadResult = .waiting) {
        guard saving == nil else { return }
        self = Self(selectionCount: selectionCount, songCount: songCount, contains: contains,
                    awaitingDownload: awaitingDownload && download == .waiting)
    }

    private mutating func start(_ edit: Edit) -> Edit? {
        switch edit {
        case .add where confirmedContains == selectionCount, .remove where confirmedContains == 0:
            return nil
        default:
            saving = edit
            return edit
        }
    }
}
