import Combine
import Foundation
import Network
import UIKit

/// Per-server sync. A refresh reads the authoritative library, while transfer callbacks
/// only refill the bounded window. Completed local copies stay usable during outages.
@MainActor final class LibrarySync: ObservableObject {
    @Published private(set) var status = "Checking library…"
    @Published private(set) var total = 0
    @Published private(set) var ready = 0
    @Published private(set) var needsRetry = false

    @Published private(set) var labels: [[String: Any]] = []
    private weak var music: Music?
    private var subscriptions: Set<AnyCancellable> = []
    private let network = NWPathMonitor()
    private var wifi = false
    private(set) var online = false
    private var catalog: OfflineLibrary?
    private var attempted = Set<String>()
    private var running = false
    private var backgroundWake: UUID?
    private var pendingRefresh = false
    private var pendingRefill = false
    private var updatingViews = false
    private var followUp: Task<Void, Never>?

    deinit { network.cancel() }

    func attach(to music: Music) {
        guard self.music == nil, !music.fixture else { return }
        self.music = music
        music.changes.sink { [weak self] change in
            guard let self, !self.updatingViews else { return }
            switch change {
            case .playlists, .library, .management, .tags:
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
        center.publisher(for: .nativeDownloadsCellularChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.request(refresh: false) }
            .store(in: &subscriptions)
        network.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            let wifi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            Task { @MainActor in
                guard let self else { return }
                self.wifi = wifi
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

    func request(refresh: Bool, retry: Bool = false) {
        guard let music, !music.fixture else { return }
        if retry { attempted.removeAll() }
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
                    status = "Offline • Downloads only"
                    continue
                }
                guard let core = music.core, let downloads = music.downloads else { continue }
                do {
                    if refresh || catalog == nil {
                        let existing = catalog
                        let previous = existing?.revision
                        let library = try await Task.detached(priority: .utility) {
                            try Self.readLibrary(core, existing: existing)
                        }.value
                        guard music.core === core, music.downloads === downloads else { continue }
                        catalog = library
                        if total != library.tracks.count { total = library.tracks.count }
                        if previous != library.revision {
                            labels = library.labels
                            music.savedSongs = library.savedSongs
                            attempted.subtract(library.removed)
                            // Wake an open label or Liked Songs after an asynchronous save or restore.
                            updatingViews = true
                            music.changes.send(.tags)
                            updatingViews = false
                        }
                    }
                    guard let library = catalog else { continue }
                    let wifi = self.wifi
                    let attempted = self.attempted
                    let (batch, obsolete) = try await Task.detached(priority: .utility) {
                        let states = try core.downloadStates(songIdsJson: "[]")
                        let marks = downloadMarks(decodeJSON(states))
                        let obsolete = library.removed.intersection(marks.keys)
                        let batch = library.batch(marks: marks, attempted: attempted, free: DownloadsModel.freeSpace(),
                                                  wifi: wifi, allowCellular: BackgroundDownloads.cellularAllowed)
                        return (batch, Array(obsolete))
                    }.value
                    guard music.core === core, music.downloads === downloads, !pendingRefresh else { continue }
                    try await downloads.remove(obsolete)
                    guard music.core === core, music.downloads === downloads, !pendingRefresh else { continue }
                    if ready != batch.ready { ready = batch.ready }
                    if !batch.songs.isEmpty {
                        self.attempted.formUnion(batch.songs.compactMap { $0["id"] as? String })
                        let result = await downloads.enqueueMany(batch.songs, cellularIDs: library.cellular.subtracting(batch.upgrades))
                        guard music.core === core, music.downloads === downloads else { continue }
                        if result.failed > 0 { pendingRefill = true }
                    }
                    report(batch)
                } catch {
                    guard music.core === core, music.downloads === downloads else { continue }
                    status = "Couldn’t sync. Downloads are still available."
                    needsRetry = true
                }
            }
        }
    }

    private func report(_ batch: OfflineLibrary.Batch) {
        needsRetry = batch.failed > 0 || batch.storageLimited
        if batch.storageLimited { status = "Low storage • Liked Songs first" }
        else if batch.active > 0 || !batch.songs.isEmpty { status = "Syncing your library" }
        else if batch.failed > 0 { status = "Some songs couldn’t download" }
        else if batch.wifiPending { status = "Waiting for Wi-Fi" }
        else { status = total > 0 ? "Available offline" : "Save music to listen offline" }
    }

    nonisolated private static func readLibrary(_ core: NativeCore, existing: OfflineLibrary?) throws -> OfflineLibrary {
        let query = existing.map { encodeJSON(["revision": $0.revision]) } ?? "{}"
        let text = try core.api(service: "fetch", endpoint: "library/sync", method: "GET", parameters: query)
        let response = decodeJSON(text)
        if let existing, response["unchanged"] as? Bool == true,
           response["revision"] as? String == existing.revision { return existing }
        let key = "ios.initialOfflineIDs"
        let saved = try core.setting(key: key, value: nil)
        let baseline = (try? JSONDecoder().decode([String].self, from: Data(saved.utf8))).map { Set($0) }
        guard let snapshot = OfflineLibrary(response, initialIDs: baseline, supportsOpus: phoneSupportsOpus) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if snapshot.revision != existing?.revision {
            try core.cacheLibrary(snapshotJson: text)
            if baseline != snapshot.initial {
                _ = try core.setting(key: key, value: encodeJSON(Array(snapshot.initial)))
            }
        }
        return snapshot
    }
}

extension Music {
    func syncLibrary() { librarySync.request(refresh: true, retry: true) }
}
