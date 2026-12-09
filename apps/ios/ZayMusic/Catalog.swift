import Combine
import Foundation

enum CatalogChange {
    case playlists(id: String, deleted: Bool)
    case library(id: String, kind: String, saved: Bool)
    case tags
    case downloads
    case queue
    case recentContexts
    case management
}

@MainActor final class Catalog: ObservableObject {
    @Published private(set) var rows: [[String: Any]] = []
    @Published private(set) var kind = "songs"
    @Published private(set) var title: String
    @Published private(set) var context: [String: Any] = [:]
    @Published private(set) var sections: [[String: Any]] = []
    @Published private(set) var extra: [String: Any] = [:]
    @Published private(set) var loading = false
    @Published private(set) var loaded = false
    @Published private(set) var error: String?
    @Published private(set) var offline = false
    private(set) var page: String
    private(set) var query = ""
    let collection: CollectionRef?
    private let seedQueueFixture: Bool

    private weak var music: Music?
    private var observation: AnyCancellable?
    private var generation = 0
    private var contextsGeneration = 0
    private var refreshAfterLoad = false
    private var deleted = false
    private static var seededFixturePages: Set<String> = []

    init(page: String, seedQueueFixture: Bool = false) {
        self.page = page
        self.title = page
        self.collection = nil
        self.seedQueueFixture = seedQueueFixture
    }

    init(collection: CollectionRef) {
        self.collection = collection
        self.seedQueueFixture = false
        self.page = "Collection"
        self.title = rowTitle(collection.seed)
        self.context = collection.seed
        self.kind = collection.kind == "artists" ? "albums" : "songs"
    }

    static let searchPages: Set<String> = ["Omnibar", "Search", "New music"]
    static let managementPages: Set<String> = ["Jobs", "Imports", "YouTube Playlists"]

    /// Pages with a saved copy show it at once and refresh behind it. Local and live pages don't need one.
    static func showsSavedCopy(_ page: String) -> Bool {
        !searchPages.contains(page) && !managementPages.contains(page) && !["Queue", "Downloads"].contains(page)
    }

    var playable: [[String: Any]] { kind == "songs" ? playableRows(rows) : [] }
    var downloadable: [[String: Any]] { kind == "songs" ? downloadableRows(rows) : [] }
    var playContext: [String: Any] { playContextValue(page: page, collection: context) }
    var recentContexts: [[String: Any]] { extra["contexts"] as? [[String: Any]] ?? [] }

    func connect(to music: Music) {
        guard observation == nil else { return }
        self.music = music
        observation = music.changes.sink { [weak self] change in self?.catalogChanged(change) }
    }

    /// A completed first attempt (even a failure) stays on screen until an explicit retry.
    func load() async {
        guard !loaded, !loading else { return }
        await read()
    }

    /// Search and Library keep the newest request, even when an older response arrives later.
    func load(page: String, query: String) async {
        guard self.page != page || self.query != query else { await load(); return }
        self.page = page
        self.query = query
        rows = []
        sections = []
        extra = [:]
        offline = false
        loaded = false
        await read()
    }

    func refresh() async {
        guard !loading else { return }
        await read()
    }

    private func read() async {
        guard !deleted else { return }
        generation += 1
        let request = generation
        let recentRequest = contextsGeneration
        let page = self.page
        let query = self.query
        let emptySearch = Self.searchPages.contains(page) && query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        loading = true
        if rows.isEmpty { error = nil }
        defer {
            if generation == request {
                loading = false
                loaded = true
                if refreshAfterLoad {
                    refreshAfterLoad = false
                    Task { [weak self] in await self?.refresh() }
                }
            }
        }
        guard let music else { error = "Cannot open local catalog."; return }
        do {
            if page == "New music" && emptySearch {
                apply(["title": page])
                return
            }
            if music.fixture && ["Home", "Liked Songs"].contains(page) {
                let songs = Self.fixtureSongs()
                var extras: [String: Any] = [:]
                if page == "Home" {
                    extras["sections"] = [["title": "Your top songs", "start": 0, "count": 5], ["title": "Rediscover", "start": 5, "count": 3]]
                    if let core = music.core {
                        if Self.seededFixturePages.insert(page).inserted {
                            let seed = encodeJSON(["kind": "albums", "id": "fixture-album-1", "name": "Fixture album 1", "artist": "ZayMusic", "coverArt": "al-fixture-1"])
                            try? await Task.detached { try core.recordContext(contextJson: seed) }.value
                        }
                        extras["contexts"] = decodeRows(await Task.detached { (try? core.recentContexts()) ?? "[]" }.value)
                    }
                    // Mirrors the core's shelves, so fixture mode shows the real Home layout.
                    let contexts = extras["contexts"] as? [[String: Any]] ?? []
                    let albums: [[String: Any]] = (1...3).map { index in
                        ["id": "fixture-album-\(index)", "name": "Fixture album \(index)", "artist": "ZayMusic",
                         "coverArt": "al-fixture-\(index)", "songCount": 2, "browseKind": "albums"]
                    }
                    let shelves: [[String: Any]] = [
                        ["id": "recentlyPlayedCollections", "title": "Recently played collections", "kind": "collections", "items": contexts],
                        ["id": "recentlyAddedAlbums", "title": "Recently added albums", "kind": "collections", "items": albums],
                        ["id": "topSongs", "title": "Your top songs", "kind": "songs", "items": Array(songs.prefix(5))],
                        ["id": "rediscover", "title": "Rediscover", "kind": "songs", "items": Array(songs.suffix(3))],
                        ["id": "recentlyPlayedSongs", "title": "Recently played songs", "kind": "songs", "items": songs],
                    ]
                    extras["shelves"] = shelves
                }
                guard generation == request else { return }
                apply(["title": page, "rows": songs, "extra": extras], keepRecentContexts: recentRequest != contextsGeneration)
                return
            }
            guard let core = music.core else { error = "Cannot open local catalog."; return }
            let needsFixture = music.fixture && (page == "Downloads" || (page == "Queue" && seedQueueFixture))
                && Self.seededFixturePages.insert(page).inserted
            let ref = collection
            if !loaded && rows.isEmpty && Self.showsSavedCopy(page), !music.fixture {
                let saved = await Task.detached {
                    decodeJSON((try? ref.map { try core.cachedCollection(kind: $0.kind, id: $0.id) } ?? core.cachedPage(page: page, query: query)) ?? "{}")
                }.value
                guard generation == request else { return }
                if !saved.isEmpty { apply(saved, keepRecentContexts: recentRequest != contextsGeneration) }
            }
            let text = try await Task.detached {
                if needsFixture { Self.seedFixture(page, core: core) }
                if let ref { return try core.openCollection(kind: ref.kind, id: ref.id) }
                return try core.browse(page: page, query: query)
            }.value
            guard generation == request else { return }
            apply(decodeJSON(text), keepRecentContexts: recentRequest != contextsGeneration)
            if kind == "jobs" { music.refreshAttention() }
        } catch {
            guard generation == request else { return }
            // Recent listening is optional on an empty search.
            self.error = emptySearch ? nil : (collection == nil ? "Could not load \(title.lowercased()). Check your connection." : "Could not open this collection. Check your connection.")
        }
    }

    func apply(_ value: [String: Any], keepRecentContexts: Bool = false) {
        rows = value["rows"] as? [[String: Any]] ?? []
        kind = value["kind"] as? String ?? "songs"
        title = value["title"] as? String ?? title
        context = value["context"] as? [String: Any] ?? context
        offline = value["offline"] as? Bool ?? false
        var extras = value["extra"] as? [String: Any] ?? [:]
        if keepRecentContexts { extras["contexts"] = extra["contexts"] }
        extra = extras
        sections = extras["sections"] as? [[String: Any]] ?? []
        error = nil
    }

    private func catalogChanged(_ change: CatalogChange) {
        if case .playlists(let id, true) = change, collection?.kind == "playlists", collection?.id == id {
            deleted = true
            generation += 1
            return
        }
        if case .recentContexts = change, page == "Home" {
            contextsGeneration += 1
            let request = contextsGeneration
            if let core = music?.core {
                Task { [weak self] in
                    let text = await Task.detached { try? core.recentContexts() }.value
                    guard let self, self.contextsGeneration == request, let text else { return }
                    self.extra["contexts"] = decodeRows(text)
                }
            }
            // Recently played collections and songs are shelves, not just shortcuts, so refresh them too.
            guard loaded || loading else { return }
            if loading { refreshAfterLoad = true }
            else { Task { [weak self] in await self?.refresh() } }
            return
        }
        guard concerns(change), loaded || loading else { return }
        if loading { refreshAfterLoad = true }
        else { Task { [weak self] in await self?.refresh() } }
    }

    nonisolated private static func fixtureSongs() -> [[String: Any]] {
        // Mirrors the loopback fixture server, whose generated covers exercise real artwork loading.
        (1...8).map { (index: Int) -> [String: Any] in
            let album = (index + 1) / 2
            return ["id": "fixture-\(index)", "title": "Fixture song \(index)", "artist": "ZayMusic", "album": "Fixture album \(album)", "albumId": "fixture-album-\(album)", "coverArt": "al-fixture-\(album)", "duration": 120 + index * 17]
        }
    }
    nonisolated private static func seedFixture(_ page: String, core: NativeCore) {
        if page == "Queue" {
            let songs = fixtureSongs()
            _ = try? core.queueCommand(command: encodeJSON(["op": "set", "songs": songs]))
            _ = try? core.queueCommand(command: encodeJSON(["op": "playNext", "songs": [songs[2]]]))
        } else if page == "Downloads" {
            let plan = decodeJSON((try? core.queueDownload(songJson: encodeJSON(["id": "offline-fixture", "title": "Offline fixture", "artist": "ZayMusic"]))) ?? "{}")
            if let ticket = plan["ticket"] as? UInt64 { try? core.failDownload(id: "offline-fixture", ticket: ticket, reason: "transport") }
        }
    }
    private func concerns(_ change: CatalogChange) -> Bool {
        switch change {
        case .playlists(let id, _):
            return ["Home", "Playlists", "Library", "Recent Collections", "Imports"].contains(page)
                || (collection?.kind == "playlists" && collection?.id == id)
                || rows.contains { catalogRowKind($0, fallback: kind) == "playlists" && $0["id"] as? String == id }
        case .library(let id, let itemKind, _):
            if Self.managementPages.contains(page) { return false }
            if itemKind == "songs" && page == "Liked Songs" { return true }
            if (itemKind == "albums" && page == "Albums") || (itemKind == "artists" && page == "Artists") { return true }
            return page == "Library" || (collection?.kind == itemKind && collection?.id == id)
                || rows.contains { catalogRowKind($0, fallback: kind) == itemKind && $0["id"] as? String == id }
        case .tags:
            return !Self.managementPages.contains(page)
        case .downloads:
            return page == "Downloads"
        case .queue:
            return page == "Queue"
        case .recentContexts:
            return page == "Recent Collections" || (page == "Library" && decodeJSON(query)["sort"] as? String == "recent")
        case .management:
            return Self.managementPages.contains(page)
        }
    }
}
