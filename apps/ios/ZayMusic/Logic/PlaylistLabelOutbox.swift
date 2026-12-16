import Foundation

/// One durable label edit. Writes run in order. Other edits can continue
/// while an uncheck is waiting for a new recording to reach its label.
struct LabelOutboxOperation: Codable, Equatable, Identifiable {
    enum Kind: String, Codable { case create, add, remove, insert, like }

    var id: String
    var sequence: UInt64
    var kind: Kind
    var playlistID: String
    /// Create only: the new label's name.
    var playlistName: String?
    /// Remove targets, inserted song IDs (undo), or the liked song's ID.
    var songIDs: [String]
    /// Add stores the songs, Like stores the song, and an undo of a pending
    /// preview stores its small label-membership request until it resolves.
    var songsJSON: String?
    /// Insert only: `encodeJSON(positions)`, each with `songId` and `index`.
    var positionsJSON: String?
    /// Sorted source song IDs of the selection that produced this edit.
    var selectionKey: [String]
    var attempts: Int = 0
    /// Seconds since the reference date; retries stay silent until this passes.
    var nextAttemptAt: Double?

    var edit: PlaylistMembership.Edit? {
        switch kind {
        case .add: return .add
        case .remove: return .remove
        default: return nil
        }
    }

    /// A second tap on a single preview. Keep the selection key even after
    /// replacing the target with the library ID required by labelRemove.
    var isPreviewUndo: Bool { kind == .remove && songsJSON != nil }

    var previewToResolve: String? {
        guard kind == .remove, songIDs.count == 1, let id = songIDs.first, id.hasPrefix("yt:") else { return nil }
        return id
    }
}

/// The ordered queue itself. Pure value semantics: the runner persists the
/// encoded form after every mutation, so a tap survives an app restart.
struct LabelOutbox: Codable, Equatable {
    private(set) var operations: [LabelOutboxOperation] = []
    private(set) var nextSequence: UInt64 = 1

    /// Library edits need only identity. A new recording still needs its
    /// metadata so an offline replay can make the same acquisition request.
    static func members(_ songs: [[String: Any]]) -> [[String: Any]] {
        songs.map { song in
            guard isLibrarySong(song), let id = song["id"] as? String else { return song }
            return ["id": id]
        }
    }

    var head: LabelOutboxOperation? { operations.first }
    var isEmpty: Bool { operations.isEmpty }

    /// A pending download must not stall other labels. A removal becomes an
    /// ordinary ordered write as soon as its exact library target is known.
    func next(at now: Date) -> LabelOutboxOperation? {
        var earliest: LabelOutboxOperation?
        for op in operations {
            guard let due = op.nextAttemptAt, due > now.timeIntervalSinceReferenceDate else { return op }
            if due < (earliest?.nextAttemptAt ?? .infinity) { earliest = op }
            if op.previewToResolve == nil { break }
        }
        return earliest
    }

    /// Exponential backoff capped at a minute: 1, 2, 4, … seconds.
    static func backoffDelay(attempts: Int) -> TimeInterval {
        guard attempts > 0 else { return 0 }
        return min(60, TimeInterval(1 << min(attempts - 1, 6)))
    }

    /// Consecutive duplicates coalesce (a repeated Like, say); opposing
    /// edits stay queued in tap order so rapid taps settle on the last
    /// intent once each earlier intent has run.
    @discardableResult
    mutating func enqueue(kind: LabelOutboxOperation.Kind, playlistID: String,
                          playlistName: String? = nil, songIDs: [String] = [],
                          songsJSON: String? = nil, positionsJSON: String? = nil,
                          selectionKey: [String] = [], id: String = UUID().uuidString) -> LabelOutboxOperation {
        let relevant = operations.filter { $0.playlistID == playlistID && $0.selectionKey == selectionKey }
        if kind == .like, let existing = relevant.first(where: { $0.kind == .like }) { return existing }
        if kind != .insert, kind != .like, let last = relevant.last(where: { $0.kind == .add || $0.kind == .remove || $0.kind == .create }),
           last.kind == kind {
            return last
        }
        let operation = LabelOutboxOperation(id: id, sequence: nextSequence, kind: kind,
                                             playlistID: playlistID, playlistName: playlistName,
                                             songIDs: songIDs, songsJSON: songsJSON,
                                             positionsJSON: positionsJSON, selectionKey: selectionKey)
        nextSequence += 1
        operations.append(operation)
        return operation
    }

    mutating func dequeue(id: String) {
        operations.removeAll { $0.id == id }
    }

    /// While the lookup is in flight another tap can keep the original add.
    /// Only change the operation whose lookup just finished.
    mutating func resolveRemoval(id: String, libraryID: String) {
        guard !libraryID.isEmpty, !libraryID.hasPrefix("yt:"),
              let index = operations.firstIndex(where: { $0.id == id && $0.previewToResolve != nil }) else { return }
        operations[index].songIDs = [libraryID]
        operations[index].attempts = 0
        operations[index].nextAttemptAt = nil
    }

    mutating func cancelPreviewRemoval(playlistID: String, selectionKey: [String]) -> Bool {
        guard let op = operations.last(where: {
            $0.playlistID == playlistID && $0.selectionKey == selectionKey && $0.previewToResolve != nil
        }) else { return false }
        dequeue(id: op.id)
        return true
    }

    /// Remove every pending edit for one label (an unstarted new label being
    /// unchecked before the server has ever seen it).
    mutating func cancelPlaylist(_ playlistID: String) {
        operations.removeAll { $0.playlistID == playlistID }
    }

    mutating func recordFailure(id: String, now: Date) {
        guard let index = operations.firstIndex(where: { $0.id == id }) else { return }
        operations[index].attempts += 1
        operations[index].nextAttemptAt = now.timeIntervalSinceReferenceDate + Self.backoffDelay(attempts: operations[index].attempts)
    }

    /// Connectivity is back: the head of the queue may run right now.
    mutating func resetDelays() {
        for index in operations.indices { operations[index].nextAttemptAt = nil }
    }

    /// A created label gained its real ID: later edits queued against the
    /// temporary ID now point at the server label.
    mutating func materialize(_ temporary: String, as real: String) {
        for index in operations.indices where operations[index].playlistID == temporary {
            operations[index].playlistID = real
        }
    }

    func operation(id: String) -> LabelOutboxOperation? { operations.first { $0.id == id } }

    /// Add/remove edits for one selection, in queue order, for rebuilding the
    /// optimistic checkmarks after a restart or a membership refresh.
    func pendingEdits(selectionKey: [String]) -> [LabelOutboxOperation] {
        operations.filter { $0.edit != nil && $0.selectionKey == selectionKey }
    }

    func pendingCreates(selectionKey: [String]) -> [LabelOutboxOperation] {
        operations.filter { $0.kind == .create && $0.selectionKey == selectionKey }
    }

    func encoded() -> String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    init() {}

    init?(encoded: String) {
        guard let data = encoded.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(LabelOutbox.self, from: data) else { return nil }
        self = decoded
    }
}

/// Everything the label sheet must remember across launches: the queue, the
/// preview downloads still in flight, and the preview-to-library resolution.
struct LabelEditStore: Codable, Equatable {
    var outbox = LabelOutbox()
    /// Selection key -> playlist ID -> preview song IDs awaiting download.
    var pendingPreviews: [String: [String: [String]]] = [:]
    /// Preview song ID -> confirmed library song ID.
    var resolvedPreviews: [String: String] = [:]

    static func key(_ selectionKey: [String]) -> String { selectionKey.joined(separator: "\u{1}") }

    func pendingPreviews(selectionKey: [String]) -> [String: Set<String>] {
        pendingPreviews[Self.key(selectionKey)]?.mapValues(Set.init) ?? [:]
    }

    mutating func recordPendingPreviews(selectionKey: [String], playlistID: String, previewIDs: Set<String>) {
        guard !previewIDs.isEmpty else { return }
        pendingPreviews[Self.key(selectionKey), default: [:]][playlistID] = previewIDs.sorted()
    }

    mutating func forgetPendingPreviews(selectionKey: [String], playlistID: String) {
        let key = Self.key(selectionKey)
        pendingPreviews[key]?[playlistID] = nil
        if pendingPreviews[key]?.isEmpty == true { pendingPreviews[key] = nil }
    }

    mutating func mergeResolvedPreviews(_ resolved: [String: String]) {
        resolvedPreviews.merge(resolved) { _, new in new }
    }

    /// Only exact video IDs can substitute for the server's confirmed mapping.
    /// Supplying no title or duration disables recording-based matching.
    func resolutions(for selection: [String], saved: SavedSongs?) -> [String: String] {
        var result: [String: String] = [:]
        for key in selection where key.hasPrefix("yt:") {
            result[key] = saved?.match(["id": key])?["id"] as? String ?? resolvedPreviews[key]
        }
        return result
    }

    /// Most sheets close before a download finishes. Retire that bookkeeping
    /// on full sync so each future tap only has to persist outstanding work.
    mutating func reconcile(saved: SavedSongs, members: [String: Set<String>]) -> Bool {
        var changed = false
        for (selection, labels) in pendingPreviews {
            for (label, videos) in labels {
                guard let filed = members[label] else { continue }
                let ids = resolutions(for: videos, saved: saved)
                guard ids.count == videos.count, ids.values.allSatisfy(filed.contains) else { continue }
                pendingPreviews[selection]?[label] = nil
                changed = true
            }
            if pendingPreviews[selection]?.isEmpty == true { pendingPreviews[selection] = nil }
        }
        for (key, id) in resolvedPreviews where saved.match(["id": key])?["id"] as? String == id {
            resolvedPreviews[key] = nil
            changed = true
        }
        return changed
    }

    func encoded() -> String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    init() {}

    init?(encoded: String) {
        guard let data = encoded.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(LabelEditStore.self, from: data) else { return nil }
        self = decoded
    }
}

/// Which taps may remove: only a single plain song. Bulk selections and the
/// file-then-like flow are add-only, so a checked label is never a trapdoor.
enum LabelToggleRules {
    static func isBulk(collectionPresent: Bool, songCount: Int) -> Bool {
        collectionPresent || songCount != 1
    }

    static func canRemove(isBulk: Bool, likeAfterFiling: Bool) -> Bool {
        !isBulk && !likeAfterFiling
    }
}

/// Removing a song's last label sends it to the server trash when its album
/// is not saved. Ask first unless a reliable source proves another home:
/// other labels that still contain the song, or a saved album.
enum LastLabelRemoval {
    static func needsConfirmation(otherLabelsContaining: Int, savedAlbum: Bool,
                                  homesReliable: Bool, savedAlbumReliable: Bool) -> Bool {
        if otherLabelsContaining > 0 && homesReliable { return false }
        if savedAlbum && savedAlbumReliable { return false }
        return true
    }
}
