import Foundation
import Network

/// Executes the durable label queue in the background while the sheet stays
/// open for the next tap. Failures never surface: the head operation keeps
/// its place, backs off, and retries when due or when the network returns.
/// The queue lives in the core's own store, so it is scoped to the server
/// whose labels it edits and survives an app restart.
@MainActor final class PlaylistLabelOutboxRunner: ObservableObject {
    enum Event {
        case created(tempID: String, realID: String, name: String)
        case added(LabelOutboxOperation, count: Int, queued: Int)
        case removed(LabelOutboxOperation, positions: [[String: Any]], removedIDs: [String])
        case inserted(LabelOutboxOperation, restored: Int)
        case liked(LabelOutboxOperation)
    }

    static let shared = PlaylistLabelOutboxRunner()
    static let storeKey = "playlistLabelOutbox.v1"
    private static let recentKey = "playlistPickerRecentPlaylists"

    @Published private(set) var revision = 0
    private(set) var store = LabelEditStore()
    private(set) var inFlightID: String?
    private var onEvent: ((Event) -> Bool)?
    private weak var listener: AnyObject?

    func observe(_ owner: AnyObject, handler: @escaping (Event) -> Bool) {
        listener = owner
        onEvent = handler
    }

    func stopObserving(_ owner: AnyObject) {
        guard listener === owner else { return }
        listener = nil
        onEvent = nil
    }

    private weak var music: Music?
    private weak var loadedCore: NativeCore?
    private var draining = false
    // Only a tap made in this process and never dispatched is safe to drop.
    // After a restart an apparently new operation may have lost its reply.
    private var unsentAdds = Set<String>()
    private var wake: Task<Void, Never>?
    private var monitor: NWPathMonitor?
    private var undoBundle: [String: [[String: Any]]] = [:]
    private var undoShownAt: Date?

    var operations: [LabelOutboxOperation] { store.outbox.operations }

    /// A reopened picker may now be looking at the library ID even though
    /// the original tap was made on the preview.
    func matches(_ op: LabelOutboxOperation, selectionKey: [String]) -> Bool {
        if op.selectionKey == selectionKey { return true }
        guard op.isPreviewUndo, selectionKey.count == 1 else { return false }
        if op.songIDs == selectionKey { return true }
        guard let preview = op.previewToResolve else { return false }
        return resolutions(for: [preview])[preview] == selectionKey.first
    }

    func pendingEdits(selectionKey: [String]) -> [LabelOutboxOperation] {
        operations.filter { $0.edit != nil && matches($0, selectionKey: selectionKey) }
    }

    func pendingCreates(selectionKey: [String]) -> [LabelOutboxOperation] {
        store.outbox.pendingCreates(selectionKey: selectionKey)
    }

    func pendingPreviews(selectionKey: [String]) -> [String: Set<String>] {
        store.pendingPreviews(selectionKey: selectionKey)
    }

    func resolutions(for selection: [String]) -> [String: String] {
        store.resolutions(for: selection, saved: music?.savedSongs)
    }

    func reconcile(_ library: OfflineLibrary, core: NativeCore) {
        guard core === loadedCore else { return }
        if store.reconcile(saved: library.savedSongs, members: library.labelMembers) { persist() }
    }

    /// Loads the persisted queue for this server, watches for connectivity,
    /// and starts draining. Safe to call repeatedly (sheet, launch hook).
    func attach(music: Music) {
        self.music = music
        guard let core = music.core else { return }
        if loadedCore !== core {
            loadedCore = core
            unsentAdds.removeAll()
            store = (try? core.setting(key: Self.storeKey, value: nil)).flatMap { LabelEditStore(encoded: $0) } ?? LabelEditStore()
            revision += 1
        }
        startMonitor()
        drain()
    }

    private func startMonitor() {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.store.outbox.resetDelays()
                self.persist()
                self.drain()
            }
        }
        monitor.start(queue: DispatchQueue(label: "io.zaymusic.label-outbox.path"))
    }

    private func persist() {
        guard let core = loadedCore, let text = store.encoded() else { return }
        _ = try? core.setting(key: Self.storeKey, value: text)
        revision += 1
    }

    // MARK: - Enqueue (called on tap; persisted before the runner starts)

    /// Persist one complete tap. A new label, its members and the optional
    /// heart must survive dismissal or termination together.
    func enqueueAdd(playlistID: String, songs: [[String: Any]], selectionKey: [String],
                    createName: String? = nil, like: Bool = false) {
        if let name = createName {
            store.outbox.enqueue(kind: .create, playlistID: playlistID, playlistName: name, selectionKey: selectionKey)
        }
        let sequence = store.outbox.nextSequence
        let add = store.outbox.enqueue(kind: .add, playlistID: playlistID,
                                       songIDs: songs.compactMap { $0["id"] as? String },
                                       songsJSON: encodeJSON(LabelOutbox.members(songs)), selectionKey: selectionKey)
        if add.sequence == sequence, !like, songs.count == 1, add.songIDs.first?.hasPrefix("yt:") == true {
            unsentAdds.insert(add.id)
        }
        if like, let song = songs.first, let id = song["id"] as? String {
            store.outbox.enqueue(kind: .like, playlistID: "", songIDs: [id],
                                 songsJSON: encodeJSON(song), selectionKey: selectionKey)
        }
        persist()
    }

    func cancelUnsentAdd(playlistID: String, selectionKey: [String]) -> Bool {
        guard let op = pendingEdits(selectionKey: selectionKey).last(where: { $0.playlistID == playlistID }),
              unsentAdds.remove(op.id) != nil else { return false }
        store.outbox.dequeue(id: op.id)
        persist()
        drain()
        return true
    }

    func cancelPreviewRemoval(playlistID: String, selectionKey: [String]) -> Bool {
        guard let undo = operations.last(where: {
            $0.playlistID == playlistID && $0.previewToResolve != nil && matches($0, selectionKey: selectionKey)
        }), store.outbox.cancelPreviewRemoval(playlistID: playlistID, selectionKey: undo.selectionKey) else { return false }
        persist()
        drain()
        return true
    }

    func enqueueRemove(playlistID: String, songs: [[String: Any]], selectionKey: [String]) {
        let ids = songs.compactMap { $0["id"] as? String }
        let preview = ids.count == 1 && ids[0].hasPrefix("yt:")
        store.outbox.enqueue(kind: .remove, playlistID: playlistID, songIDs: ids,
                             songsJSON: preview ? encodeJSON(LabelMembershipRead.request(songs)) : nil,
                             selectionKey: selectionKey)
        persist()
    }

    @discardableResult
    func enqueueInsert(playlistID: String, positions: [[String: Any]]) -> LabelOutboxOperation {
        let selectionKey = positions.compactMap { $0["songId"] as? String }.sorted()
        let op = store.outbox.enqueue(kind: .insert, playlistID: playlistID,
                                      songIDs: positions.compactMap { $0["songId"] as? String },
                                      positionsJSON: encodeJSON(positions), selectionKey: selectionKey)
        persist()
        return op
    }

    /// A membership read proved a queued preview landed (or failed): stop
    /// tracking it as pending.
    func forgetPendingPreviews(selectionKey: [String], playlistID: String) {
        guard store.pendingPreviews(selectionKey: selectionKey)[playlistID] != nil else { return }
        store.forgetPendingPreviews(selectionKey: selectionKey, playlistID: playlistID)
        persist()
    }

    /// Merges preview resolution learned during a membership read.
    func mergeResolvedPreviews(_ resolved: [String: String]) {
        let current = resolutions(for: Array(resolved.keys))
        guard resolved.contains(where: { current[$0.key] != $0.value }) else { return }
        store.mergeResolvedPreviews(resolved)
        persist()
    }

    /// Unchecking a brand-new label before its create has started cancels
    /// the create and its queued add; nothing reaches the server.
    func cancelUnstartedCreate(tempID: String) -> Bool {
        guard let create = store.outbox.operations.first(where: { $0.kind == .create && $0.playlistID == tempID }),
              create.id != inFlightID else { return false }
        unsentAdds.subtract(operations.filter { $0.playlistID == tempID }.map(\.id))
        store.outbox.cancelPlaylist(tempID)
        persist()
        drain()
        return true
    }

    // MARK: - Undo (removals only; no other destinations are mentioned)

    func presentUndo(_ bundle: [String: [[String: Any]]]) {
        undoBundle = bundle
        undoShownAt = Date()
        showUndoToast()
    }

    func accumulateUndo(playlistID: String, positions: [[String: Any]]) {
        if undoShownAt.map({ Date().timeIntervalSince($0) > 6 }) ?? true { undoBundle = [:] }
        undoBundle[playlistID, default: []] += positions
        undoShownAt = Date()
        showUndoToast()
    }

    private func showUndoToast() {
        guard let music, !undoBundle.isEmpty else { return }
        let bundle = undoBundle
        music.toasts.show("Labels removed", style: .success) { [weak self] in
            guard let self else { return }
            self.undoBundle = [:]
            self.undoShownAt = nil
            for (playlistID, positions) in bundle { self.enqueueInsert(playlistID: playlistID, positions: positions) }
            self.drain()
        }
    }

    // MARK: - Drain

    func drain() {
        guard let music, let core = music.core, loadedCore === core else { return }
        wake?.cancel()
        wake = nil
        guard !draining, let head = store.outbox.next(at: Date()) else { return }
        if let due = head.nextAttemptAt {
            let delay = due - Date().timeIntervalSinceReferenceDate
            if delay > 0 {
                wake = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    self?.drain()
                }
                return
            }
        }
        draining = true
        Task { [weak self] in
            guard let self else { return }
            while let op = self.store.outbox.next(at: Date()) {
                guard let music = self.music, music.core === core else { break }
                if let due = op.nextAttemptAt, due > Date().timeIntervalSinceReferenceDate { break }
                self.inFlightID = op.id
                self.unsentAdds.remove(op.id)
                do {
                    if let previewID = op.previewToResolve {
                        try await self.resolveRemoval(op, previewID: previewID, core: core)
                        self.inFlightID = nil
                        continue
                    }
                    let event = try await Self.execute(op, core: core)
                    self.inFlightID = nil
                    guard music.core === core else { break }
                    self.finish(op, event: event, core: core)
                } catch {
                    self.inFlightID = nil
                    if music.core === core {
                        self.store.outbox.recordFailure(id: op.id, now: Date())
                        self.persist()
                    }
                    break
                }
            }
            self.draining = false
            if self.store.outbox.head != nil { self.drain() }
        }
    }

    /// Never send a yt: ID to labelRemove. Resolve in the durable runner so
    /// dismissing the picker or restarting the app can't lose the second tap.
    private func resolveRemoval(_ op: LabelOutboxOperation, previewID: String, core: NativeCore) async throws {
        let known = resolutions(for: [previewID])
        let request = known[previewID].map { encodeJSON(["songIds": [$0]]) }
            ?? op.songsJSON ?? encodeJSON(["songIds": [previewID], "previews": [previewID: [:]]])
        let text = try await Task.detached {
            try core.api(service: "fetch", endpoint: "library/label-membership", method: "POST", parameters: request)
        }.value
        guard music?.core === core, store.outbox.operation(id: op.id) != nil else { return }
        guard let read = LabelMembershipRead(decodeJSON(text), previous: known) else { throw CocoaError(.fileReadCorruptFile) }
        switch read.removal(of: previewID, from: op.playlistID) {
        case .waiting:
            store.outbox.recordFailure(id: op.id, now: Date())
        case .unnecessary:
            store.outbox.dequeue(id: op.id)
            store.forgetPendingPreviews(selectionKey: op.selectionKey, playlistID: op.playlistID)
            _ = onEvent?(.removed(op, positions: [], removedIDs: []))
        case .remove(let libraryID):
            store.mergeResolvedPreviews([previewID: libraryID])
            store.outbox.resolveRemoval(id: op.id, libraryID: libraryID)
        }
        persist()
    }

    private enum Outcome {
        case created(String)
        case added(count: Int, queued: Int)
        case removed(positions: [[String: Any]], removedIDs: [String])
        case inserted
        case liked
    }

    private func finish(_ op: LabelOutboxOperation, event: Outcome, core: NativeCore) {
        guard let music = self.music, music.core === core else { return }
        store.outbox.dequeue(id: op.id)
        switch event {
        case .created(let realID):
            store.outbox.materialize(op.playlistID, as: realID)
            music.librarySync.noteCreatedLabel(id: realID, name: op.playlistName ?? "")
            touchRecent(realID)
            music.changes.send(.playlists(id: realID, deleted: false))
        case .added(_, let queued):
            let ids = op.songIDs.filter { !$0.hasPrefix("yt:") }
            music.savedSongs.restore(ids)
            if !ids.isEmpty {
                music.librarySync.noteConfirmedLabelEdit(playlistID: op.playlistID, songIDs: ids, added: true)
            }
            for id in ids where music.listenLater.contains(["id": id]) {
                music.listenLater.apply(["id": id], included: false)
            }
            if queued > 0 {
                store.recordPendingPreviews(selectionKey: op.selectionKey, playlistID: op.playlistID,
                                            previewIDs: Set(op.songIDs.filter { $0.hasPrefix("yt:") }))
            } else {
                store.forgetPendingPreviews(selectionKey: op.selectionKey, playlistID: op.playlistID)
            }
            touchRecent(op.playlistID)
            music.changes.send(.playlists(id: op.playlistID, deleted: false))
            if queued > 0 { music.changes.send(.management) }
        case .removed(_, let removedIDs):
            // removedIDs are only the songs that lost their last home.
            // Every requested id is absent from this label, even on a replay.
            music.librarySync.noteConfirmedLabelEdit(playlistID: op.playlistID, songIDs: op.songIDs, added: false)
            if !removedIDs.isEmpty { music.savedSongs.remove(removedIDs) }
            store.forgetPendingPreviews(selectionKey: op.selectionKey, playlistID: op.playlistID)
            touchRecent(op.playlistID)
            music.changes.send(.playlists(id: op.playlistID, deleted: false))
        case .inserted:
            music.librarySync.noteConfirmedLabelEdit(playlistID: op.playlistID, songIDs: op.songIDs, added: true)
            music.savedSongs.restore(op.songIDs)
            music.changes.send(.playlists(id: op.playlistID, deleted: false))
        case .liked:
            music.changes.send(.library(id: op.songIDs.first ?? "", kind: "songs", saved: true))
            music.changes.send(.management)
        }
        persist()
        let handled: Bool
        switch event {
        case .created(let realID): handled = onEvent?(.created(tempID: op.playlistID, realID: realID, name: op.playlistName ?? "")) ?? false
        case .added(let count, let queued): handled = onEvent?(.added(op, count: count, queued: queued)) ?? false
        case .removed(let positions, let removedIDs):
            handled = onEvent?(.removed(op, positions: positions, removedIDs: removedIDs)) ?? false
            if !handled, !op.isPreviewUndo, !positions.isEmpty { accumulateUndo(playlistID: op.playlistID, positions: positions) }
        case .inserted: handled = onEvent?(.inserted(op, restored: op.songIDs.count)) ?? false
        case .liked: handled = onEvent?(.liked(op)) ?? false
        }
        _ = handled
    }

    private func touchRecent(_ id: String) {
        guard !id.isEmpty else { return }
        let recent = UserDefaults.standard.stringArray(forKey: Self.recentKey) ?? []
        UserDefaults.standard.set(Array(([id] + recent.filter { $0 != id }).prefix(50)), forKey: Self.recentKey)
    }

    // MARK: - Execution (core calls off the main actor)

    nonisolated private static func rows(_ json: String?) -> [[String: Any]] {
        guard let json else { return [] }
        return decodeRows(json)
    }

    private static func command(_ command: [String: Any], core: NativeCore) async throws -> [String: Any] {
        let json = encodeJSON(command)
        return try await Task.detached { decodeJSON(try core.playlistCommand(command: json)) }.value
    }

    private static func execute(_ op: LabelOutboxOperation, core: NativeCore) async throws -> Outcome {
        switch op.kind {
        case .create:
            let name = op.playlistName ?? ""
            // A retry may be adopting a label the killed run already created.
            if let existing = await adoptedPlaylistID(name: name, core: core) {
                return .created(existing)
            }
            let result = try await command(["op": "create", "name": name], core: core)
            guard let id = createdPlaylistID(result) else { throw CocoaError(.fileReadCorruptFile) }
            return .created(id)
        case .add:
            let result = try await Task.detached {
                let json = encodeJSON(["op": "labelAdd", "id": op.playlistID, "songs": rows(op.songsJSON)])
                return decodeJSON(try core.playlistCommand(command: json))
            }.value
            guard let added = result["added"] as? Int, let queued = result["queued"] as? Int else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return .added(count: added, queued: queued)
        case .remove:
            let result = try await command(["op": "labelRemove", "id": op.playlistID, "songIds": op.songIDs], core: core)
            guard let positions = result["removed"] as? [[String: Any]] else { throw CocoaError(.fileReadCorruptFile) }
            return .removed(positions: positions, removedIDs: result["removedIds"] as? [String] ?? [])
        case .insert:
            for position in Self.rows(op.positionsJSON) {
                guard let songID = position["songId"] as? String, let index = position["index"] as? Int else { continue }
                // A retry after a partial insert must not duplicate the song.
                let entries = try await Task.detached { () throws -> [[String: Any]] in
                    let text = try core.api(service: "rest", endpoint: "getPlaylist", method: "GET",
                                            parameters: encodeJSON(["id": op.playlistID]))
                    let playlist = decodeJSON(text)["playlist"] as? [String: Any] ?? [:]
                    return playlist["entry"] as? [[String: Any]] ?? []
                }.value
                if entries.indices.contains(index), entries[index]["id"] as? String == songID { continue }
                _ = try await Self.command(["op": "insert", "id": op.playlistID, "songId": songID, "index": index], core: core)
            }
            return .inserted
        case .like:
            let song = decodeJSON(op.songsJSON ?? "{}")
            guard song["id"] as? String != nil else { throw CocoaError(.fileReadCorruptFile) }
            let json = encodeJSON(["op": isLibrarySong(song) ? "save" : "likePreview", "kind": "songs", "item": song])
            _ = try await Task.detached { try core.libraryCommand(command: json) }.value
            return .liked
        }
    }

    private static func adoptedPlaylistID(name: String, core: NativeCore) async -> String? {
        let page = await Task.detached { (try? core.browse(page: "Playlists", query: "")) ?? "{}" }.value
        let rows = decodeJSON(page)["rows"] as? [[String: Any]] ?? []
        return rows.first(where: { rowTitle($0).localizedCaseInsensitiveCompare(name) == .orderedSame })?["id"] as? String
    }

}
