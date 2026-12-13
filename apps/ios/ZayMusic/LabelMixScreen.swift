import SwiftUI

/// A mix is a view of its labels, never a new saved playlist. The order in
/// which the listener picked the labels breaks ties for Match any.
struct LabelMixScreen: View {
    @EnvironmentObject private var music: Music
    @State private var mode = LabelMatch.all
    @State private var groups: [[[String: Any]]] = []
    @State private var songs: [[String: Any]] = []
    @State private var entries: [CatalogRow] = []
    @State private var unavailable = false
    @State private var revision = 0
    @State private var readGeneration = 0
    @State private var retryTask: Task<Void, Never>?
    @State private var retryAttempt = 0
    let labels: [CollectionRef]

    var body: some View {
        List {
            LabelMixHeader(labels: labels, mode: $mode, songs: songs)
            if groups.isEmpty && unavailable {
                ContentUnavailableView {
                    Label("You're offline", systemImage: "icloud.slash")
                } description: {
                    Text("Saved songs will appear here when the connection returns.")
                }
            } else if groups.isEmpty {
                ProgressView("Finding songs…").frame(maxWidth: .infinity)
            } else if songs.isEmpty {
                ContentUnavailableView("No matching songs", systemImage: "music.note",
                                       description: Text(mode == .all ? "Try Match any or choose different labels." : "These labels have no songs."))
            } else {
                LabelMixTracks(songs: songs, entries: entries)
            }
        }
        .listStyle(.plain)
        .navigationTitle("Label mix")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: revision) { await load(resetRetry: true) }
        .refreshable { await load(resetRetry: true) }
        .onChange(of: mode) { _, _ in updateTracks() }
        .onReceive(music.changes) { change in
            switch change {
            case .playlists(let id, _) where labels.contains(where: { $0.id == id }): revision += 1
            case .tags, .library: revision += 1
            default: break
            }
        }
    }

    private func updateTracks() {
        songs = mode.songs(in: groups)
        entries = CatalogRow.entries(songs, kind: "songs")
    }

    private func load(resetRetry: Bool = true) async {
        if resetRetry {
            retryAttempt = 0
            retryTask?.cancel()
            retryTask = nil
        }
        readGeneration += 1
        let generation = readGeneration
        guard let core = music.core else {
            unavailable = true
            scheduleRetry(generation: generation, core: nil)
            return
        }
        unavailable = false
        if groups.isEmpty {
            let ids = labels.map(\.id)
            let cached = await Task.detached(priority: .userInitiated) {
                ids.compactMap { id -> [[String: Any]]? in
                    guard let text = try? core.cachedCollection(kind: "playlists", id: id) else { return nil }
                    return decodeJSON(text)["rows"] as? [[String: Any]]
                }
            }.value
            guard !Task.isCancelled, generation == readGeneration, music.core === core else { return }
            // A partial library can turn Match all into incorrect results.
            if cached.count == labels.count {
                groups = cached
                updateTracks()
            }
        }
        do {
            var loaded: [[[String: Any]]] = []
            for label in labels {
                loaded.append(try await music.collectionSongs("playlists", id: label.id))
                guard !Task.isCancelled, generation == readGeneration, music.core === core else { return }
            }
            groups = loaded
            updateTracks()
            retryAttempt = 0
            retryTask?.cancel()
            retryTask = nil
        } catch {
            guard !Task.isCancelled, generation == readGeneration, music.core === core else { return }
            // Cached groups stay on screen; the read retries silently behind them.
            unavailable = true
            scheduleRetry(generation: generation, core: core)
        }
    }

    /// Silent bounded retry of a failed read. The timer captures its generation
    /// and core, so a newer load (new labels, refresh, reconnect) wins and the
    /// stale timer never fires.
    private func scheduleRetry(generation: Int, core: NativeCore?) {
        guard let delay = ReadRetryPolicy.delay(afterAttempt: retryAttempt + 1) else { return }
        retryAttempt += 1
        retryTask?.cancel()
        retryTask = Task {
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            let coreUnchanged = core.map { music.core === $0 } ?? (music.core == nil)
            guard ReadRetryPolicy.isCurrent(request: generation, generation: readGeneration,
                                            cancelled: Task.isCancelled), coreUnchanged else { return }
            await load(resetRetry: false)
        }
    }
}

private struct LabelMixHeader: View {
    @EnvironmentObject private var music: Music
    let labels: [CollectionRef]
    @Binding var mode: LabelMatch
    let songs: [[String: Any]]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(labels.map { rowTitle($0.seed) }.joined(separator: " · "))
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            Picker("Match labels", selection: $mode) {
                ForEach(LabelMatch.allCases, id: \.self) { option in Text(option.rawValue).tag(option) }
            }
            .pickerStyle(.segmented)
            if !songs.isEmpty {
                Button { music.shuffle("off", songs: songs, context: [:]) } label: {
                    Label("Shuffle \(songs.count) \(songs.count == 1 ? "song" : "songs")", systemImage: "shuffle")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Theme.accent, in: Capsule())
                        .foregroundStyle(.black)
                }
                .buttonStyle(.plain)
            }
        }
        .listRowSeparator(.hidden)
    }
}

private struct LabelMixTracks: View {
    @EnvironmentObject private var music: Music
    let songs: [[String: Any]]
    let entries: [CatalogRow]

    var body: some View {
        ForEach(entries) { entry in
            SongRow(song: entry.value) {
                music.playRows(songs, sections: [], at: entry.index, context: [:])
            }
        }
    }
}
