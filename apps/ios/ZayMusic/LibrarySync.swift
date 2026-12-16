import Combine
import Foundation
import Network
import UIKit

/// Per-server sync. A refresh reads the authoritative library, while transfer callbacks
/// only refill the bounded window. Completed local copies stay usable during outages.
@MainActor final class LibrarySync: ObservableObject {
    @Published private(set) var paused = DownloadPause.load()
    @Published private var syncStatus = "Checking library…"
    var status: String { paused ? "Downloads paused" : syncStatus }
    @Published private(set) var total = 0
    @Published private(set) var ready = 0
    @Published private(set) var optimization: (done: Int, total: Int)?
    @Published private(set) var labels: [[String: Any]] = []
    private weak var music: Music?
    private var subscriptions: Set<AnyCancellable> = []
    private let network = NWPathMonitor()
    @Published private(set) var online = false
    private var catalog: OfflineLibrary?
    private var retries = DownloadRetryTracker()
    private var syncFailures = 0
    private var checkedOpusPlayback = Set<OpusPlaybackFormat>()
    private var retryTask: Task<Void, Never>?
    private var running = false
    private var backgroundWake: UUID?
    private var pendingRefresh = false
    private var editVersion = 0
    private var pendingRefill = false
    private var updatingViews = false
    private var followUp: Task<Void, Never>?

    /// Space the system says apps may use for important data, such as offline playback.
    nonisolated static func freeSpace() -> UInt64 {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let available = values?.volumeAvailableCapacityForImportantUsage, available > 0 else { return 0 }
        return UInt64(available)
    }

    deinit { network.cancel() }

    func attach(to music: Music) {
        guard self.music == nil, !music.fixture else { return }
        self.music = music
        music.changes.sink { [weak self] change in
            guard let self, !self.updatingViews else { return }
            switch change {
            case .playlists, .library, .management, .tags:
                // A confirmed edit begins here, often before the label sheet
                // hears about it. Bumping the version makes any sync read
                // already in flight discard its stale snapshot on completion
                // and re-read instead of overwriting newer local state.
                self.editVersion += 1
                self.afterMutation()
            default: break
            }
        }.store(in: &subscriptions)
        let center = NotificationCenter.default
        center.publisher(for: .nativeSessionDrained)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let self, let source = note.object as? BackgroundDownloads,
                      source === self.music?.downloads else { return }
                self.backgroundWake = note.userInfo?["token"] as? UUID
                self.request(refresh: false)
            }
            .store(in: &subscriptions)
        center.publisher(for: .nativeTransferEnded)
            .throttle(for: .seconds(1), scheduler: DispatchQueue.main, latest: true)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.request(refresh: false) }
            .store(in: &subscriptions)
        network.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor in
                guard let self else { return }
                self.online = available
                self.request(refresh: available, retry: available)
            }
        }
        network.start(queue: DispatchQueue(label: "io.zaymusic.sync.path"))
    }

    /// The membership write may complete before a newly acquired song is indexed.
    /// Fold related edits into one refresh and check again as server work settles.
    private func afterMutation() {
        followUp?.cancel()
        followUp = Task { [weak self] in
            for delay in [1, 10, 20, 60] {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                self?.request(refresh: true)
            }
        }
    }

    /// Instant label-sheet seed from the in-memory catalog, or nil when no
    /// complete snapshot exists yet (the sheet then uses its on-disk cache).
    struct LabelSeed {
        let rows: [[String: Any]]
        let albumIDs: Set<String>
    }

    func labelSeed(forSongIDs songIDs: [String]) -> LabelSeed? {
        guard let catalog else { return nil }
        return LabelSeed(rows: catalog.labelChoices(forSongIDs: songIDs), albumIDs: catalog.albumIDs)
    }

    /// A server-confirmed label edit folds into the local sets immediately,
    /// so reopening the sheet cannot show the pre-edit checkmarks. Unknown
    /// labels invalidate the snapshot and force the next sync to re-read.
    /// Either way the version bump discards any read already in flight.
    func noteConfirmedLabelEdit(playlistID: String, songIDs: [String], added: Bool) {
        editVersion += 1
        guard var current = catalog, !playlistID.isEmpty else { return }
        guard current.labels.contains(where: { $0["id"] as? String == playlistID }) else {
            catalog = nil
            return
        }
        current.applyLabelMembership(playlistID: playlistID, songIDs: songIDs, added: added)
        catalog = current
        labels = current.labels
    }

    func noteCreatedLabel(id: String, name: String) {
        editVersion += 1
        guard var current = catalog else { return }
        current.registerCreatedLabel(id: id, name: name)
        catalog = current
        labels = current.labels
    }

    func hasOtherHome(_ song: [String: Any], excluding label: String) -> Bool {
        guard let catalog, let id = song["id"] as? String else { return false }
        if let album = song["albumId"] as? String, catalog.albumIDs.contains(album) { return true }
        return catalog.labelMembers.contains { $0.key != label && $0.value.contains(id) }
    }

    func setPaused(_ value: Bool) {
        guard value != paused else { return }
        DownloadPause.save(value)
        paused = value
        if value { retryTask?.cancel(); retryTask = nil }
        music?.downloads?.applyPausePreference()
        if !value { request(refresh: true, retry: true) }
    }

    /// One bounded silent retry. Firing while paused drops the wake (resume
    /// restarts retries); firing offline drops it too (reconnect restarts).
    private func scheduleRetry(after delay: TimeInterval, refresh: Bool) {
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled, !self.paused, self.online else { return }
            self.request(refresh: refresh)
        }
    }

    private func scheduleRetry(refresh: Bool) {
        guard !paused, let due = retries.nextDueDate(after: Date()) else { return }
        scheduleRetry(after: max(0, due.timeIntervalSinceNow), refresh: refresh)
    }

    func request(refresh: Bool, retry: Bool = false) {
        guard let music, !music.fixture else { return }
        if retry {
            retries.reset()
            syncFailures = 0
            retryTask?.cancel()
            retryTask = nil
        }
        pendingRefresh = pendingRefresh || refresh
        pendingRefill = true
        guard !running else { return }
        running = true
        Task {
            defer {
                running = false
                if let token = backgroundWake {
                    backgroundWake = nil
                    BackgroundSessionEvents.shared.complete("io.zaymusic.downloads", matching: token)
                }
            }
            while pendingRefill {
                let refresh = pendingRefresh
                pendingRefill = false
                pendingRefresh = false
                guard online else {
                    syncStatus = "Offline • Downloads only"
                    continue
                }
                guard let core = music.core, let downloads = music.downloads else { continue }
                do {
                    if refresh || catalog == nil {
                        let version = editVersion
                        let existing = catalog
                        let previous = existing?.revision
                        let library = try await Task.detached(priority: .utility) {
                            try Self.readLibrary(core, existing: existing)
                        }.value
                        guard music.core === core, music.downloads === downloads else { continue }
                        guard version == editVersion else { pendingRefresh = true; pendingRefill = true; continue }
                        catalog = library
                        PlaylistLabelOutboxRunner.shared.reconcile(library, core: core)
                        if total != library.tracks.count { total = library.tracks.count }
                        if previous != library.revision {
                            labels = library.labels
                            music.savedSongs = library.savedSongs
                            var later = library.listenLater
                            later.saving = music.listenLater.saving
                            music.listenLater = later
                            retries.forget(library.removed)
                            retries.forget(later.streamOnlyIDs)
                            // Wake an open label or Liked Songs after an asynchronous save or restore.
                            updatingViews = true
                            music.changes.send(.tags(artists: library.followedArtistIDs))
                            updatingViews = false
                        }
                    }
                    guard let library = catalog else { continue }
                    let retries = self.retries
                    let paused = self.paused
                    let (batch, obsolete, updatedRetries) = try await Task.detached(priority: .utility) {
                        let states = try core.downloadStates(songIdsJson: "[]")
                        let marks = downloadMarks(decodeJSON(states))
                        var tracker = retries
                        // Only settled current files clear retry debt. Retained old
                        // copies stay playable without forgetting a failed upgrade.
                        tracker.forget(library.settledDownloads(in: marks))
                        tracker.observeFailed(marks.filter { $0.value.failed }.map(\.key), at: Date())
                        let obsolete = library.obsoleteDownloads(in: marks)
                        let batch = library.batch(marks: marks, attempted: tracker.blocked(at: Date()), free: Self.freeSpace(), paused: paused)
                        return (batch, Array(obsolete), tracker)
                    }.value
                    guard music.core === core, music.downloads === downloads, !pendingRefresh else { continue }
                    self.retries = updatedRetries
                    if !obsolete.isEmpty {
                        self.retries.forget(obsolete)
                        try await downloads.remove(obsolete)
                        // Recheck free space after cleanup before starting more transfers.
                        pendingRefill = true
                        continue
                    }
                    if ready != batch.ready { ready = batch.ready }
                    if ready == total, batch.optimized < batch.optimizingTotal {
                        if optimization?.done != batch.optimized || optimization?.total != batch.optimizingTotal {
                            optimization = (batch.optimized, batch.optimizingTotal)
                        }
                    } else if optimization != nil { optimization = nil }
                    // Metadata, removals and the ready count stay current while paused.
                    // The user may have paused during either await above.
                    guard !self.paused else { continue }
                    let checks = OpusPlaybackFormat.requiredChecks(for: batch.songs).subtracting(checkedOpusPlayback)
                    if !checks.isEmpty {
                        let playable = await OfflineOpusItem.checkPlayback(checks)
                        guard music.core === core, music.downloads === downloads,
                              !pendingRefresh, !self.paused else { continue }
                        guard playable else {
                            syncStatus = "Can’t verify offline playback"
                            throw CocoaError(.fileReadUnsupportedScheme)
                        }
                        checkedOpusPlayback.formUnion(checks)
                    }
                    if !batch.songs.isEmpty {
                        let now = Date()
                        for song in batch.songs {
                            if let id = song["id"] as? String { self.retries.recordAttempt(id, at: now) }
                        }
                        _ = await downloads.enqueueMany(batch.songs)
                        guard music.core === core, music.downloads === downloads else { continue }
                    }
                    report(batch)
                    // Only a real pending retry gets a timer. An upgrade may
                    // still be able to free space when new songs cannot fit.
                    scheduleRetry(refresh: false)
                } catch {
                    guard music.core === core, music.downloads === downloads else { continue }
                    syncFailures += 1
                    if let delay = DownloadRetryPolicy.delay(afterAttempt: syncFailures) {
                        scheduleRetry(after: delay, refresh: true)
                    }
                }
            }
        }
    }

    func editListenLater(_ song: [String: Any], included: Bool) async {
        guard let music, let core = music.core, !music.listenLater.saving,
              included ? music.listenLater.canAdd(song) : music.listenLater.contains(song) else { return }
        music.listenLater.saving = true
        defer { music.listenLater.saving = false }
        let row = music.listenLater.canonical(song)
        let body = encodeJSON(["song": row, "included": included])
        do {
            let result = try await Task.detached {
                try core.api(service: "fetch", endpoint: "library/listen-later", method: "POST", parameters: body)
            }.value
            guard music.core === core else { return }
            guard decodeJSON(result)["ok"] as? Bool == true else { throw CocoaError(.fileReadCorruptFile) }
            editVersion += 1
            music.listenLater.apply(row, included: included)
            music.toasts.show(included ? "Added to Listen Later" : "Removed from Listen Later", style: .success)
        } catch {
            music.toasts.show("Couldn’t update Listen Later. Try again.", style: .error)
        }
        request(refresh: true)
    }

    private func report(_ batch: OfflineLibrary.Batch) {
        syncFailures = 0
        syncStatus = batch.status(total: total, retryScheduled: retries.nextDueDate(after: Date()) != nil)
    }

    nonisolated private static func readLibrary(_ core: NativeCore, existing: OfflineLibrary?) throws -> OfflineLibrary {
        var parameters = ["listenLater": "true"]
        parameters["revision"] = existing?.revision
        let query = encodeJSON(parameters)
        let text = try core.api(service: "fetch", endpoint: "library/sync", method: "GET", parameters: query)
        let response = decodeJSON(text)
        if let existing, response["unchanged"] as? Bool == true,
           response["revision"] as? String == existing.revision { return existing }
        guard let snapshot = OfflineLibrary(response) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if snapshot.revision != existing?.revision {
            try core.cacheLibrary(snapshotJson: text)
        }
        return snapshot
    }
}

extension Music {
    func setListenLater(_ song: [String: Any], included: Bool) async {
        await librarySync.editListenLater(song, included: included)
    }

    func syncLibrary() { librarySync.request(refresh: true, retry: true) }
}
