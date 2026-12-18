import Combine
import Foundation

enum CatalogChange {
    case playlists(id: String, deleted: Bool)
    case library(id: String, kind: String, saved: Bool)
    case tags(artists: Set<String>?)
    case downloads
    case queue
    case recentContexts
    case management
}

@MainActor final class Catalog: ObservableObject {
    @Published private(set) var rows: [[String: Any]] = [] {
        didSet { rowsRevision &+= 1 }
    }
    private(set) var rowsRevision = 0
    @Published private(set) var kind = "songs"
    @Published private(set) var title: String
    @Published private(set) var context: [String: Any] = [:]
    @Published private(set) var sections: [[String: Any]] = []
    @Published private(set) var extra: [String: Any] = [:]
    @Published private(set) var loading = false
    @Published private(set) var loaded = false
    @Published private(set) var error: String? {
        didSet {
            if error != oldValue, let error, !error.isEmpty {
                ReportLog.shared.recordError(error, type: "catalog")
            }
        }
    }
    @Published private(set) var offline = false
    @Published private(set) var hasCollectionCopy = false
    @Published private(set) var savingPlaylist = false
    private(set) var page: String
    private(set) var query = ""
    let collection: CollectionRef?

    private weak var music: Music?
    private var observation: AnyCancellable?
    private var generation = 0
    private var contextsGeneration = 0
    private var refreshAfterLoad = false
    private var deleted = false
    private var releaseTask: Task<Void, Never>?
    private var confirmedFollow: Bool?
    private var searchDelay: Task<Void, Never>?
    private var submittedTerm: String?
    private var playlistWrite: Task<Void, Never>?
    private var readRetryTask: Task<Void, Never>?
    private var readRetryAttempt = 0
    private static var seededFixturePages: Set<String> = []

    init(page: String) {
        self.page = page
        self.title = page
        self.collection = nil
    }

    init(collection: CollectionRef) {
        self.collection = collection
        self.page = "Collection"
        self.title = rowTitle(collection.seed)
        self.context = collection.seed
    }

    static let searchPages: Set<String> = ["Omnibar", "Search", "New music"]

    /// Pages with a saved copy show it at once and refresh behind it. Local and live pages don't need one.
    static func showsSavedCopy(_ page: String) -> Bool {
        !searchPages.contains(page) && !["Queue", "Downloads"].contains(page)
    }

    var playable: [[String: Any]] { kind == "songs" ? playableRows(rows) : [] }
    var downloadable: [[String: Any]] { kind == "songs" ? downloadableRows(rows) : [] }
    var playContext: [String: Any] { playContextValue(page: page, collection: context) }
    var recentContexts: [[String: Any]] { extra["contexts"] as? [[String: Any]] ?? [] }
    var collectionKind: String { page == "Liked Songs" ? "liked" : collection?.kind ?? "" }
    var artistAlbums: [[String: Any]] { extra["artistAlbums"] as? [[String: Any]] ?? [] }
    var artistSingles: [[String: Any]] { extra["artistSingles"] as? [[String: Any]] ?? [] }
    var collectionTracks: [[String: Any]] {
        collectionKind == "artists" ? extra["artistSongs"] as? [[String: Any]] ?? [] : playable
    }
    var ownsPlaylist: Bool { collectionKind == "playlists" && context["readonly"] as? Bool == false }
    var showsCollectionActions: Bool {
        hasCollectionCopy && (!["liked", "genres"].contains(collectionKind) || !collectionTracks.isEmpty)
    }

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
        searchDelay?.cancel()
        cancelReadRetry()
        rows = []
        sections = []
        extra = [:]
        offline = false
        loaded = false
        await read()
    }

    func clearSearch() {
        guard Self.searchPages.contains(page) else { return }
        generation += 1
        searchDelay?.cancel()
        cancelReadRetry()
        submittedTerm = nil
        query = ""
        loading = false
        loaded = false
        refreshAfterLoad = false
        rows = []
        sections = []
        extra = [:]
    }

    /// Submit skips only the typing delay. It never starts a duplicate request.
    func expediteSearch(_ text: String) {
        if query == text { searchDelay?.cancel() }
        else { submittedTerm = text }
    }

    private enum SearchSource { case library, saved, live }

    /// Start both local reads immediately. Only a live search waits for a
    /// typing pause. Library updates can reuse the displayed query's order.
    private func search(core: NativeCore, query: String, request: Int, reuseOnline: Bool) async {
        if reuseOnline {
            let merged = await Task.detached(priority: .userInitiated) {
                SearchProgress.refreshLibrary(query: query,
                    cached: try? core.cachedPage(page: "New music", query: query),
                    library: { try? core.browse(page: "Search", query: query) })
            }.value
            guard generation == request, music?.core === core else { return }
            if let merged { apply(merged); return }
        }
        let immediate = submittedTerm == query || loaded
        submittedTerm = nil
        let delay = Task<Void, Never> {
            if !immediate { try? await Task.sleep(for: .milliseconds(query.count == 1 ? 500 : 230)) }
        }
        searchDelay = delay
        var results = SearchProgress()
        await withTaskGroup(of: (SearchSource, String?).self) { group in
            group.addTask {
                (.library, try? core.browse(page: "Search", query: query))
            }
            if !loaded {
                group.addTask { (.saved, try? core.cachedPage(page: "New music", query: query)) }
            }
            group.addTask { [weak self] in
                await delay.value
                guard await self?.generation == request else { return (.live, nil) }
                return (.live, try? core.browse(page: "New music", query: query))
            }
            for await (source, response) in group {
                guard generation == request, music?.core === core else { group.cancelAll(); return }
                guard let response else { continue }
                let update = await Task.detached(priority: .userInitiated) { [results] () -> (SearchProgress, [String: Any])? in
                    var next = results
                    let value = decodeJSON(response)
                    if source == .saved {
                        guard next.receiveCached(value) else { return nil }
                    } else {
                        next.receive(value, local: source == .library)
                    }
                    return (next, next.snapshot(query: query))
                }.value
                guard generation == request, music?.core === core else { group.cancelAll(); return }
                guard let update else { continue }
                results = update.0
                apply(update.1)
            }
        }
        guard generation == request, music?.core === core else { return }
        searchDelay = nil
        if results.orderPending && !Task.isCancelled {
            let completed = await Task.detached(priority: .userInitiated) { [results] in
                var final = results
                return final.finishOrder(query: query) { try? core.browse(page: "New music", query: query) }
            }.value
            guard music?.core === core, ReadRetryPolicy.isCurrent(request: request,
                    generation: generation, cancelled: Task.isCancelled) else { return }
            if let completed { apply(completed) }
        } else if results.online == nil {
            error = "Couldn’t search online. Check your connection."
        }
    }

    func refresh(libraryChanged: Bool = false) async {
        guard !loading, !savingPlaylist else { return }
        // A pull-to-refresh is an explicit retry, so it restarts the bound.
        cancelReadRetry()
        await read(libraryChanged: libraryChanged)
    }

    private func cancelReadRetry() {
        readRetryTask?.cancel()
        readRetryTask = nil
        readRetryAttempt = 0
    }

    /// Silent bounded retry of a failed read; saved rows stay on screen behind it.
    /// The timer captures its generation, so a newer query, refresh or playlist
    /// write (each bumps `generation`) can never be followed by a stale retry.
    private func scheduleReadRetry(request: Int) {
        guard !deleted, generation == request,
              let delay = ReadRetryPolicy.delay(afterAttempt: readRetryAttempt + 1) else { return }
        readRetryAttempt += 1
        readRetryTask?.cancel()
        readRetryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self,
                  ReadRetryPolicy.isCurrent(request: request, generation: self.generation,
                                            cancelled: Task.isCancelled),
                  !self.deleted else { return }
            await self.read()
        }
    }

    private func read(libraryChanged: Bool = false) async {
        guard !deleted else { return }
        generation += 1
        let request = generation
        releaseTask?.cancel()
        releaseTask = nil
        confirmedFollow = nil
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
                    Task { [weak self] in await self?.refresh(libraryChanged: true) }
                }
            }
        }
        guard let music else { error = "Cannot open local catalog."; scheduleReadRetry(request: request); return }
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
            guard let core = music.core else { error = "Cannot open local catalog."; scheduleReadRetry(request: request); return }
            if page == "Omnibar" && !emptySearch && !isYouTubeLink(query) {
                await search(core: core, query: query, request: request,
                             reuseOnline: libraryChanged && loaded && !offline && error == nil)
                if generation == request, error != nil { scheduleReadRetry(request: request) }
                return
            }
            let needsFixture = music.fixture && page == "Queue" && music.playbackMode == .standard
                && Self.seededFixturePages.insert(page).inserted
            let ref = collection
            if !loaded && rows.isEmpty && Self.showsSavedCopy(page), !music.fixture {
                let saved = await Task.detached {
                    if let ref { return (try? Self.readCollection(ref, core: core, cached: true)) ?? [:] }
                    return decodeJSON((try? core.cachedPage(page: page, query: query)) ?? "{}")
                }.value
                guard generation == request, music.core === core else { return }
                if !saved.isEmpty { apply(saved, keepRecentContexts: recentRequest != contextsGeneration) }
            }
            let value = try await Task.detached {
                if needsFixture { Self.seedQueueFixture(core: core) }
                if let ref { return try Self.readCollection(ref, core: core, cached: false) }
                let response = decodeJSON(try core.browse(page: page, query: query))
                if page == "Search", !emptySearch, !isYouTubeLink(query) {
                    var local = SearchProgress()
                    local.receive(response, local: true)
                    return local.snapshot(query: query)
                }
                return response
            }.value
            guard generation == request, music.core === core else { return }
            apply(value, keepRecentContexts: recentRequest != contextsGeneration)
            if let ref, ref.kind == "artists", !offline {
                let order = !(value["pendingOrder"] as? [String] ?? []).isEmpty
                if order || extra["artistReleasesPending"] as? Bool == true {
                    finishArtist(id: ref.id, core: core, request: request, stage: order ? .order : .releases)
                }
            }
        } catch {
            guard generation == request else { return }
            if extra["artistReleasesPending"] as? Bool == true { releaseFailed() }
            // Recent listening is optional on an empty search.
            self.error = emptySearch ? nil : (collection == nil ? "Could not load \(title.lowercased()). Check your connection." : "Could not open this collection. Check your connection.")
            if !emptySearch { scheduleReadRetry(request: request) }
        }
    }

    nonisolated private static func readCollection(_ ref: CollectionRef, core: NativeCore, cached: Bool) throws -> [String: Any] {
        guard ref.kind == "artists" else {
            return decodeJSON(cached
                ? try core.cachedCollection(kind: ref.kind, id: ref.id)
                : try core.openCollection(kind: ref.kind, id: ref.id))
        }
        let response = decodeJSON(cached
            ? try core.cachedCollection(kind: "artistPage", id: ref.id)
            : try core.artistOverview(id: ref.id))
        let stage: ArtistPageStage = cached ? .cached : .overview
        return stage.collection(response) {
            decodeRows((try? core.cachedCollection(kind: "artistSongs", id: ref.id)) ?? "[]")
        }
    }

    private enum ArtistCompletion { case order, releases, popular }

    /// Release expansion is independent of the initial load and pull-to-refresh.
    /// A newer request always owns the page, even if the old server call is slow.
    private func finishArtist(id: String, core: NativeCore, request: Int, stage: ArtistCompletion) {
        releaseTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let expanded = await Task.detached(priority: .utility) { () -> [String: Any] in
                if stage == .order {
                    guard let text = try? core.completeArtistOrder(id: id) else { return [:] }
                    return ["artistSongs": decodeRows(text)]
                }
                guard let text = try? (stage == .popular ? core.artistPopular(id: id)
                                                          : core.artistDiscography(id: id)) else { return [:] }
                return ArtistPageStage.expanded.collection(decodeJSON(text)) { [] }
            }.value
            guard let self, self.music?.core === core, self.collection?.id == id,
                  ReadRetryPolicy.isCurrent(request: request, generation: self.generation,
                                            cancelled: Task.isCancelled) else { return }
            self.releaseTask = nil
            switch stage {
            case .order:
                if let songs = expanded["artistSongs"] as? [[String: Any]], !songs.isEmpty {
                    self.extra["artistSongs"] = songs
                }
            case .releases:
                guard !expanded.isEmpty else { self.releaseFailed(); return }
                self.apply(expanded)
                if ArtistPageStage.needsPopular(expanded) {
                    self.finishArtist(id: id, core: core, request: request, stage: .popular)
                }
            case .popular:
                // Optional enrichment must never hide working releases or show a release error.
                if let songs = expanded["rows"] as? [[String: Any]], !songs.isEmpty {
                    self.rows = songs
                    self.extra["artistSongs"] = songs
                }
            }
        }
    }

    private func releaseFailed() {
        extra["artistReleasesPending"] = false
        extra["artistReleasesFailed"] = true
    }

    func apply(_ value: [String: Any], keepRecentContexts: Bool = false) {
        rows = value["rows"] as? [[String: Any]] ?? []
        kind = value["kind"] as? String ?? "songs"
        title = value["title"] as? String ?? title
        var updated = value["context"] as? [String: Any] ?? context
        if let confirmedFollow { updated["starred"] = confirmedFollow ? true : nil }
        context = updated
        offline = value["offline"] as? Bool ?? false
        var extras = value["extra"] as? [String: Any] ?? [:]
        if keepRecentContexts { extras["contexts"] = extra["contexts"] }
        extra = extras
        sections = extras["sections"] as? [[String: Any]] ?? []
        if !collectionKind.isEmpty { hasCollectionCopy = true }
        error = nil
        cancelReadRetry()
    }

    func movePlaylistTrack(from: Int, destination: Int) {
        guard let target = playlistMoveTarget(from: from, destination: destination, count: rows.count),
              let songId = rows[from]["id"] as? String else { return }
        var updated = rows
        let song = updated.remove(at: from)
        updated.insert(song, at: target)
        savePlaylist(["op": "move", "from": from, "to": target, "songId": songId],
                     rows: updated, failure: "Could not save the label order.")
    }

    func removePlaylistTrack(_ song: [String: Any]) {
        guard let index = song["playlistIndex"] as? Int, rows.indices.contains(index),
              let songId = song["id"] as? String, rows[index]["id"] as? String == songId else { return }
        var updated = rows
        updated.remove(at: index)
        savePlaylist(["op": "remove", "index": index, "songId": songId],
                     rows: updated, failure: "Could not remove the song.") { music, result in
            let core = music.core
            let removed = result["removedIds"] as? [String] ?? []
            if !removed.isEmpty { music.savedSongs.remove(removed) }
            let message = removed.contains(songId) ? "Removed from your library" : "Removed from \(self.title)"
            music.toasts.show(message, style: .success) {
                Task {
                    await self.playlistWrite?.value
                    guard self.music?.core === core else { return }
                    self.restorePlaylistTrack(song, at: index, id: songId)
                }
            }
        }
    }

    private func restorePlaylistTrack(_ song: [String: Any], at index: Int, id songId: String) {
        guard index <= rows.count else {
            music?.toasts.show("Could not restore the song. The label changed.", style: .error)
            return
        }
        var updated = rows
        updated.insert(song, at: index)
        savePlaylist(["op": "insert", "index": index, "songId": songId],
                     rows: updated, failure: "Could not restore the song.", isUndo: true) { music, _ in
            music.savedSongs.restore([songId])
        }
    }

    private func savePlaylist(_ command: [String: Any], rows updated: [[String: Any]], failure: String,
                              isUndo: Bool = false, onSuccess: ((Music, [String: Any]) -> Void)? = nil) {
        guard !savingPlaylist, !deleted, ownsPlaylist, let id = collection?.id, let music, let core = music.core,
              isUndo || !offline else { return }
        let before = rows
        let envelope = encodeJSON(command.merging(["id": id]) { _, id in id })
        // An in-flight catalog response can predate this write. Read again once it finishes.
        generation += 1
        cancelReadRetry()
        loading = false
        loaded = true
        refreshAfterLoad = false
        savingPlaylist = true
        rows = updated.enumerated().map { index, row in
            var row = row
            row["playlistIndex"] = index
            return row
        }
        playlistWrite = Task {
            let result = await Task.detached { try? core.playlistCommand(command: envelope) }.value
            savingPlaylist = false
            playlistWrite = nil
            guard !deleted, music.core === core else { return }
            if let result {
                music.changes.send(.playlists(id: id, deleted: false))
                onSuccess?(music, decodeJSON(result))
                if isUndo { music.toasts.show("Song restored", style: .success) }
            } else {
                rows = before
                music.toasts.show(failure, style: .error)
                await refresh()
            }
        }
    }

    private func catalogChanged(_ change: CatalogChange) {
        if let ref = collection, ref.kind == "artists" {
            // Follow state can change while an overview or expansion is in flight.
            // A confirmed change survives those responses without a second browse.
            switch change {
            case .library(let id, "artists", let saved) where id == ref.id:
                confirmFollow(saved)
                return
            case .tags(let artists) where ref.id.hasPrefix("ytartist:"):
                if let artists { confirmFollow(artists.contains(ref.id)) }
                return
            default: break
            }
        }
        if case .playlists(let id, true) = change, collection?.kind == "playlists", collection?.id == id {
            deleted = true
            generation += 1
            cancelReadRetry()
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
        else { Task { [weak self] in await self?.refresh(libraryChanged: true) } }
    }

    private func confirmFollow(_ saved: Bool) {
        confirmedFollow = saved
        if present(context["starred"]) != saved { context["starred"] = saved ? true : nil }
    }

    nonisolated private static func fixtureSongs() -> [[String: Any]] {
        // Mirrors the loopback fixture server, whose generated covers exercise real artwork loading.
        (1...8).map { (index: Int) -> [String: Any] in
            let album = (index + 1) / 2
            return ["id": "fixture-\(index)", "title": "Fixture song \(index)", "artist": "ZayMusic", "album": "Fixture album \(album)", "albumId": "fixture-album-\(album)", "coverArt": "al-fixture-\(album)", "duration": 120 + index * 17]
        }
    }
    nonisolated private static func seedQueueFixture(core: NativeCore) {
        let songs = fixtureSongs()
        _ = try? core.queueCommand(command: encodeJSON(["op": "set", "songs": songs]))
        _ = try? core.queueCommand(command: encodeJSON(["op": "playNext", "songs": [songs[2]]]))
    }

    private func concerns(_ change: CatalogChange) -> Bool {
        switch change {
        case .playlists(let id, _):
            return ["Home", "Playlists", "Library", "Recent Collections"].contains(page)
                || (collection?.kind == "playlists" && collection?.id == id)
                || rows.contains { catalogRowKind($0, fallback: kind) == "playlists" && $0["id"] as? String == id }
        case .library(let id, let itemKind, _):
            if id.isEmpty && itemKind == "songs" {
                return collection != nil || ["Library", "Home", "Liked Songs", "Albums", "Playlists"].contains(page)
            }
            if itemKind == "songs" && page == "Liked Songs" { return true }
            if (itemKind == "albums" && page == "Albums") || (itemKind == "artists" && page == "Artists") { return true }
            return page == "Library" || (collection?.kind == itemKind && collection?.id == id)
                || rows.contains { catalogRowKind($0, fallback: kind) == itemKind && $0["id"] as? String == id }
        case .tags:
            // Online release tracks and transfer state don't depend on library tags.
            return collectionKind != "newAlbums" && !["Downloads", "New music"].contains(page)
        case .downloads:
            return page == "Downloads"
        case .queue:
            return page == "Queue"
        case .recentContexts:
            return page == "Recent Collections" || (page == "Library" && decodeJSON(query)["sort"] as? String == "recent")
        case .management:
            return false
        }
    }
}
