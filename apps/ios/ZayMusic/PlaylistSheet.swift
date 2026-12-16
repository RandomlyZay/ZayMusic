import SwiftUI

struct PlaylistSelection: Identifiable {
    let id = UUID()
    let songs: [[String: Any]]
    let title: String?
    let collection: [String: Any]?
    let kind: String?

    private(set) var likeAfterFiling = false
    private(set) var displayedSong: [String: Any]?

    init(song: [String: Any], likeAfterFiling: Bool = false, displayedSong: [String: Any]? = nil) {
        self.init(songs: [song])
        self.likeAfterFiling = likeAfterFiling
        self.displayedSong = displayedSong
    }
    init(songs: [[String: Any]]) { self.init(songs: songs, title: nil) }
    init(songs: [[String: Any]], title: String?) {
        self.songs = songs
        self.title = title
        collection = nil
        kind = nil
    }
    init(album: [String: Any]) { self.init(collection: album, kind: "newAlbums") }
    init(collection: [String: Any], kind: String, loadedSongs: [[String: Any]] = []) {
        songs = loadedSongs
        title = nil
        self.collection = collection
        self.kind = kind
    }
}

struct PlaylistPickerSheet: View {
    @Environment(Music.self) private var music
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = PlaylistPickerModel()
    @State private var detent: PresentationDetent = .medium
    @State private var choseInitialDetent = false
    @State private var query = ""
    @State private var playlistName = ""
    @State private var naming = false
    let selection: PlaylistSelection

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Choose labels")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button { dismiss() } label: {
                            Image(systemName: "xmark")
                                .frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("Close")
                    }
                }
        }
        .presentationDetents([.medium, .large], selection: $detent)
        .toastOverlay()
        .environmentObject(model.toasts)
        .task {
            repeat {
                await model.load(selection, music: music)
                if model.phase == .ready { break }
                do { try await Task.sleep(for: .seconds(10)) } catch { break }
            } while !Task.isCancelled
        }
        .task(id: model.hasPendingDownloads) {
            guard model.hasPendingDownloads else { return }
            var delay = 300
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                await model.refreshDownloads(music: music)
                delay = min(delay * 2, 3000)
            }
        }
        .onDisappear { model.detach(music: music) }
        .onChange(of: model.phase) { _, phase in
            guard !choseInitialDetent, phase == .ready || phase == .offline else { return }
            choseInitialDetent = true
            if model.choices.count > 8 { detent = .large }
        }
        .confirmationDialog("Remove the song's only label?",
                            isPresented: Binding(get: { model.confirmationChoiceID != nil },
                                                 set: { if !$0 { model.cancelRemoval() } }),
                            presenting: model.confirmationChoice) { choice in
            Button("Remove label", role: .destructive) { model.confirmRemoval(choice.id) }
                .frame(minHeight: 44)
            Button("Keep label", role: .cancel) { model.cancelRemoval() }
                .frame(minHeight: 44)
        } message: { choice in
            Text("If “\(choice.name)” is the last label and the album isn’t saved, this song will leave your library. You can undo it right away.")
        }
    }

    private var content: some View {
        ScrollViewReader { scroll in
            PlaylistPickerSearch(enabled: model.choices.count > 8, query: $query) {
                list
            }
            .onChange(of: model.createdID) { _, id in
                guard let id else { return }
                scroll.scrollTo(id)
            }
        }
        .alert("New label", isPresented: $naming) {
            TextField("New label name", text: $playlistName)
            Button("Create") {
                query = ""
                model.create(name: playlistName)
            }
                .disabled(playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        }
    }

    private var visibleChoices: [PlaylistChoice] {
        let filter = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return filter.isEmpty ? model.choices : model.choices.filter { $0.name.localizedStandardContains(filter) }
    }

    private var list: some View {
        List {
            Section {
                PlaylistSelectionHeader(selection: selection, count: model.songCount)
                if selection.likeAfterFiling {
                    Text("Tap a label to save this song and like it.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Section {
                NewPlaylistRow {
                    playlistName = ""
                    naming = true
                }
                .disabled(!model.canCreate)
            }
            PlaylistPickerStatus(phase: model.phase, hasPlaylists: !model.choices.isEmpty,
                                 hasMatches: !visibleChoices.isEmpty, songCount: model.songCount)
            ForEach(visibleChoices) { choice in
                AnyView(PlaylistChoiceRow(choice: choice, mark: model.mark(choice),
                                          disabled: !model.canToggle(choice, selection: selection)) {
                    model.toggle(choice, selection: selection)
                })
                .id(choice.id)
            }
        }
        .listStyle(.plain)
    }
}

private struct PlaylistPickerSearch<Content: View>: View {
    let enabled: Bool
    @Binding var query: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        if enabled {
            content().searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                                 prompt: "Search labels")
        } else {
            content()
        }
    }
}

private struct PlaylistSelectionHeader: View {
    let selection: PlaylistSelection
    let count: Int?

    private var singleSong: [String: Any]? {
        selection.displayedSong ?? (selection.songs.count == 1 ? selection.songs.first : nil)
    }
    private var title: String {
        if let collection = selection.collection { return rowTitle(collection) }
        if let singleSong { return rowTitle(singleSong) }
        return selection.title ?? playlistSongCount(count ?? selection.songs.count)
    }
    private var subtitle: String? {
        if let singleSong { return singleSong["artist"] as? String }
        guard selection.collection != nil || selection.title != nil,
              let count = count ?? selection.collection?["songCount"] as? Int else { return nil }
        return playlistSongCount(count)
    }

    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(item: selection.collection ?? singleSong ?? [:],
                        kind: selection.kind.map(ArtKind.init(catalogKind:)) ?? (singleSong == nil ? .other : .song))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body.weight(.semibold))
                    .accessibilityIdentifier("playlist-selected-song")
                if let singleSong, selection.collection == nil, selection.displayedSong != nil || !isLibrarySong(singleSong) {
                    SearchTrackSubtitle(details: SearchTrackDetails(song: singleSong))
                } else if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .lineLimit(2)
        }
    }
}

private struct NewPlaylistRow: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: "plus")
                    .font(.title3.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .background(Theme.elevated, in: RoundedRectangle(cornerRadius: 4))
                    .accessibilityHidden(true)
                Text("New label").fontWeight(.semibold)
                Spacer()
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct PlaylistPickerStatus: View {
    let phase: PlaylistPickerModel.Phase
    let hasPlaylists: Bool
    let hasMatches: Bool
    let songCount: Int?

    var body: some View {
        switch phase {
        case .loading:
            ProgressView("Loading labels…")
                .frame(maxWidth: .infinity, minHeight: 44)
        case .offline, .failed:
            if !hasPlaylists {
                Label("Offline", systemImage: "wifi.slash").foregroundStyle(.secondary)
            }
        case .ready:
            if songCount == 0 {
                Text("No songs to add").foregroundStyle(.secondary)
            } else if !hasPlaylists {
                Text("No labels yet").foregroundStyle(.secondary)
            } else if !hasMatches {
                Text("No matching labels").foregroundStyle(.secondary)
            }
        }
    }
}

private struct PlaylistChoiceRow: View {
    let choice: PlaylistChoice
    let mark: PlaylistMembership.Mark
    let disabled: Bool
    let action: () -> Void

    private var membership: PlaylistMembership { choice.membership }
    private var count: String { playlistSongCount(membership.songCount) }
    private var indicator: (symbol: String, color: Color, description: String) {
        switch mark {
        case .none: return ("circle", .secondary, "Not with this label")
        case .some: return ("minus.circle.fill", .secondary, "Some songs with this label")
        case .all: return ("checkmark.circle.fill", Theme.accent, "With this label")
        }
    }

    var body: some View {
        control.accessibilityRepresentation {
            Toggle(choice.name, isOn: Binding(get: { mark == .all }, set: { _ in action() }))
                .disabled(disabled)
                .accessibilityIdentifier("playlist-choice-\(choice.id)")
                .accessibilityValue("\(count), \(indicator.description)")
        }
    }

    @ViewBuilder private var control: some View {
        // Add-only selections keep a full-color check. A disabled Button
        // would dim the entire row, even though the label is selected.
        if disabled && mark == .all {
            content
        } else {
            Button(action: action) { content }
                .buttonStyle(.plain)
                .disabled(disabled)
        }
    }

    private var content: some View {
        HStack(spacing: 12) {
            ArtworkView(item: choice.artwork, kind: .playlist, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(choice.name).fontWeight(.medium).lineLimit(2)
                Text(count).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Image(systemName: indicator.symbol)
                .font(.title2)
                .foregroundStyle(indicator.color)
                .accessibilityHidden(true)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

private func playlistSongCount(_ count: Int) -> String {
    count == 1 ? "1 song" : "\(count) songs"
}

private struct PlaylistChoice: Identifiable {
    let id: String
    let artwork: [String: Any]
    var membership: PlaylistMembership

    var name: String { rowTitle(artwork) }
    var contains: Int { artwork["contains"] as? Int ?? 0 }
    var songCount: Int { artwork["songCount"] as? Int ?? 0 }

    init?(row: [String: Any], selectionCount: Int, awaitingDownload: Bool = false) {
        guard let id = row["id"] as? String, !id.isEmpty else { return nil }
        self.id = id
        artwork = row
        membership = PlaylistMembership(selectionCount: selectionCount, songCount: row["songCount"] as? Int ?? 0,
                                         contains: row["contains"] as? Int ?? 0, awaitingDownload: awaitingDownload)
    }
}

/// Every tap is saved at once: the checkmark flips immediately, the edit is
/// persisted to the durable queue, and the sheet stays open for more taps.
/// Saves that fail keep their checkmark and retry silently in the runner.
@MainActor private final class PlaylistPickerModel: ObservableObject {
    enum Phase: Equatable { case loading, ready, offline, failed(String) }

    @Published private(set) var phase: Phase = .loading
    @Published private(set) var choices: [PlaylistChoice] = []
    @Published private(set) var songCount: Int?
    @Published private(set) var createdID: String?
    @Published var confirmationChoiceID: String?
    let toasts = Toasts()

    private var sourceSongs: [[String: Any]] = []
    private var selectionKey: [String] = []
    private var songs: [[String: Any]] = []
    private var newPreviewLabels = Set<String>()
    private var songsHavePreviews = false
    private var sourceWasOffline = false
    private weak var loadedCore: NativeCore?
    private var activeSelection: PlaylistSelection?
    private var loading = false
    private var revision = 0
    private var homesReliable = false
    private var savedAlbumIDs: Set<String> = []
    private var savedAlbumReliable = false
    private var undoBundle: [String: [[String: Any]]] = [:]
    private var undoShownAt: Date?
    private var undoToastID: UUID?

    private let runner = PlaylistLabelOutboxRunner.shared
    private static let recentKey = "playlistPickerRecentPlaylists"

    var canCreate: Bool { canInteract }
    var canInteract: Bool { !songs.isEmpty && loadedCore != nil && !isFailed }
    private var isFailed: Bool { if case .failed = phase { return true }; return false }
    var hasPendingDownloads: Bool { choices.contains { $0.membership.awaitingDownload } }

    var confirmationChoice: PlaylistChoice? {
        guard let confirmationChoiceID else { return nil }
        return choices.first { $0.id == confirmationChoiceID }
    }

    func mark(_ choice: PlaylistChoice) -> PlaylistMembership.Mark {
        choices.first { $0.id == choice.id }?.membership.mark ?? choice.membership.mark
    }

    func canToggle(_ choice: PlaylistChoice, selection: PlaylistSelection) -> Bool {
        guard canInteract, !choice.membership.blocksEditing(needsDownload: songsHavePreviews),
              choice.artwork["readonly"] as? Bool != true else { return false }
        let bulk = LabelToggleRules.isBulk(collectionPresent: selection.collection != nil, songCount: songs.count)
        if !LabelToggleRules.canRemove(isBulk: bulk, likeAfterFiling: selection.likeAfterFiling) {
            return mark(choice) != .all
        }
        return true
    }

    func load(_ selection: PlaylistSelection, music: Music) async {
        guard !loading else { return }
        guard let core = music.core else {
            phase = .failed("Check your server connection and try again.")
            return
        }
        loadedCore = core
        activeSelection = selection
        runner.attach(music: music)
        runner.observe(self) { [weak self] event in self?.handle(event) ?? false }
        loading = true
        if choices.isEmpty { phase = .loading }
        defer { loading = false }
        var before = revision
        do {
            let loaded = try await loadSongs(selection, music: music, core: core)
            guard !Task.isCancelled, music.core === core else { return }
            let source = loaded.source
            sourceSongs = source.songs
            selectionKey = source.selectionKey
            songCount = sourceSongs.count
            songs = PlaylistSheetLogic.applying(runner.resolutions(for: selectionKey), to: sourceSongs)
            songsHavePreviews = PlaylistSheetLogic.hasPreviews(songs)
            if choices.isEmpty {
                let ids = songs.compactMap { $0["id"] as? String }
                let recent = recentPlaylists()
                let cached: [[String: Any]]
                if let seed = music.librarySync.labelSeed(forSongIDs: ids) {
                    savedAlbumIDs = seed.albumIDs
                    cached = PlaylistSheetLogic.ordered(seed.rows, recent: recent)
                } else {
                    cached = await Task.detached {
                        PlaylistSheetLogic.ordered(Self.cachedChoices(core: core, songIDs: Set(ids)), recent: recent)
                    }.value
                    guard !Task.isCancelled, music.core === core else { return }
                }
                // Cached choices are actionable, but never prove another home.
                let pending = runner.pendingPreviews(selectionKey: selectionKey)
                choices = cached.compactMap { row in
                    PlaylistChoice(row: row, selectionCount: ids.count,
                                   awaitingDownload: (row["id"] as? String).flatMap { pending[$0] } != nil)
                }
                replayPendingIntents()
                if !choices.isEmpty { phase = .ready }
            }
            before = revision
            let read = try await readMembership(core: core)
            guard before == revision, !Task.isCancelled, music.core === core else { return }
            apply(read, core: core, music: music, sourceOffline: loaded.offline)
        } catch {
            guard before == revision, !Task.isCancelled, music.core === core else { return }
            homesReliable = false
            savedAlbumReliable = false
            phase = .offline
        }
    }

    func refreshDownloads(music: Music) async {
        guard !loading, let core = music.core, core === loadedCore, hasPendingDownloads else { return }
        let before = revision
        // A missed poll leaves the durable pending intent in place.
        guard let read = try? await readMembership(core: core),
              before == revision, !loading, !Task.isCancelled, music.core === core else { return }
        apply(read, core: core, music: music, sourceOffline: sourceWasOffline)
    }

    /// The sheet is gone: pending queue work continues in the runner, and a
    /// still-visible Undo moves to the app-level toast so it stays tappable.
    func detach(music: Music) {
        runner.stopObserving(self)
        guard !undoBundle.isEmpty, toasts.message?.id == undoToastID else { return }
        let bundle = undoBundle
        undoBundle = [:]
        undoToastID = nil
        toasts.dismiss()
        runner.attach(music: music)
        runner.presentUndo(bundle)
    }

    func toggle(_ choice: PlaylistChoice, selection: PlaylistSelection) {
        guard let current = choices.first(where: { $0.id == choice.id }),
              canToggle(current, selection: selection) else { return }
        let edit: PlaylistMembership.Edit = current.membership.mark == .all ? .remove : .add
        // A download can finish between two taps in the same sheet. Undo
        // that new choice just as directly as when the download is pending.
        if edit == .remove, !newPreviewLabels.contains(choice.id),
           !current.membership.pendingPreview(needsDownload: songsHavePreviews),
           needsLastLabelConfirmation(choiceID: choice.id) {
            confirmationChoiceID = choice.id
            return
        }
        applyToggle(id: choice.id, edit: edit)
    }

    func confirmRemoval(_ id: String) {
        confirmationChoiceID = nil
        guard let current = choices.first(where: { $0.id == id }), current.membership.mark == .all else { return }
        applyToggle(id: id, edit: .remove)
    }

    func cancelRemoval() { confirmationChoiceID = nil }

    private func applyToggle(id: String, edit: PlaylistMembership.Edit) {
        guard canInteract, let index = choices.firstIndex(where: { $0.id == id }) else { return }
        if edit == .remove { newPreviewLabels.remove(id) }
        else if songsHavePreviews && songs.count == 1 { newPreviewLabels.insert(id) }
        // Unchecking a new label whose create has not started cancels both.
        if edit == .remove, runner.cancelUnstartedCreate(tempID: id) {
            choices.remove(at: index)
            if createdID == id { createdID = nil }
            revision += 1
            return
        }
        guard !choices[index].membership.blocksEditing(needsDownload: songsHavePreviews) else { return }
        var copy = choices[index]
        let pending = copy.membership.pendingPreview(needsDownload: songsHavePreviews)
        let canceled = edit == .remove
            ? pending && runner.cancelUnsentAdd(playlistID: id, selectionKey: selectionKey)
            : runner.cancelPreviewRemoval(playlistID: id, selectionKey: selectionKey)
        if canceled, copy.membership.saving != nil {
            copy.membership.cancelUnsent(edit == .add ? .remove : .add)
            choices[index] = copy
            revision += 1
            return
        }
        let started = copy.membership.request(edit, needsDownload: songsHavePreviews)
        guard started != nil || copy.membership.saving != nil else { return }
        choices[index] = copy
        revision += 1
        switch edit {
        case .add:
            runner.enqueueAdd(playlistID: id, songs: songs, selectionKey: selectionKey,
                              like: activeSelection?.likeAfterFiling == true)
        case .remove:
            runner.enqueueRemove(playlistID: id, songs: pending ? sourceSongs : songs, selectionKey: selectionKey)
        }
        runner.drain()
    }

    func create(name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, canInteract else { return }
        guard !choices.contains(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
            toasts.show("That label already exists.", style: .info)
            return
        }
        let tempID = "new:\(UUID().uuidString)"
        guard var choice = PlaylistChoice(row: ["id": tempID, "name": name, "songCount": 0], selectionCount: songs.count) else { return }
        _ = choice.membership.request(.add, needsDownload: songsHavePreviews)
        if songsHavePreviews && songs.count == 1 { newPreviewLabels.insert(tempID) }
        revision += 1
        choices.insert(choice, at: 0)
        createdID = tempID
        runner.enqueueAdd(playlistID: tempID, songs: songs, selectionKey: selectionKey,
                          createName: name, like: activeSelection?.likeAfterFiling == true)
        runner.drain()
    }

    private func needsLastLabelConfirmation(choiceID: String) -> Bool {
        guard songs.count == 1, let song = songs.first else { return false }
        let other = choices.filter { $0.id != choiceID && $0.membership.mark != .none }.count
        let saved = (song["albumId"] as? String).map { savedAlbumIDs.contains($0) } ?? false
        return LastLabelRemoval.needsConfirmation(otherLabelsContaining: other, savedAlbum: saved,
                                                  homesReliable: homesReliable, savedAlbumReliable: savedAlbumReliable)
    }

    /// Rebuilds the optimistic checkmarks from the persisted queue (restart,
    /// or a refresh landing while saves are in flight).
    private func replayPendingIntents() {
        for op in runner.pendingCreates(selectionKey: selectionKey)
        where !choices.contains(where: { $0.id == op.playlistID }) {
            guard let name = op.playlistName,
                  let choice = PlaylistChoice(row: ["id": op.playlistID, "name": name, "songCount": 0], selectionCount: songs.count) else { continue }
            choices.insert(choice, at: 0)
            if createdID == nil { createdID = op.playlistID }
        }
        for op in runner.pendingEdits(selectionKey: selectionKey) {
            guard let edit = op.edit, let index = choices.firstIndex(where: { $0.id == op.playlistID }) else { continue }
            var copy = choices[index]
            _ = copy.membership.request(edit, needsDownload: songsHavePreviews)
            choices[index] = copy
        }
    }

    private func handle(_ event: PlaylistLabelOutboxRunner.Event) -> Bool {
        switch event {
        case .added(let op, _, _), .removed(let op, _, _), .inserted(let op, _), .liked(let op):
            guard runner.matches(op, selectionKey: selectionKey) else { return false }
        case .created(let tempID, _, _):
            guard choices.contains(where: { $0.id == tempID }) else { return false }
        }
        revision += 1
        switch event {
        case .created(let tempID, let realID, let name):
            guard let index = choices.firstIndex(where: { $0.id == tempID }) else { return true }
            if newPreviewLabels.remove(tempID) != nil { newPreviewLabels.insert(realID) }
            let old = choices[index]
            var row = old.artwork
            row["id"] = realID
            row["name"] = name
            row["songCount"] = old.membership.songCount
            if var choice = PlaylistChoice(row: row, selectionCount: songs.count) {
                choice.membership = old.membership
                choices[index] = choice
            }
            if createdID == tempID { createdID = realID }
        case .added(let op, let count, let queued):
            guard let index = choices.firstIndex(where: { $0.id == op.playlistID }) else { return true }
            var copy = choices[index]
            _ = copy.membership.finish(.added(count: count, queued: queued))
            choices[index] = copy
        case .removed(let op, let positions, _):
            if let index = choices.firstIndex(where: { $0.id == op.playlistID }) {
                var copy = choices[index]
                _ = copy.membership.finish(.removed(count: positions.count))
                choices[index] = copy
            }
            if !op.isPreviewUndo, !positions.isEmpty { accumulateUndo(playlistID: op.playlistID, positions: positions) }
        case .inserted(let op, let restored):
            guard let index = choices.firstIndex(where: { $0.id == op.playlistID }),
                  choices[index].membership.saving == .add else { return true }
            var copy = choices[index]
            _ = copy.membership.finish(.added(count: restored, queued: 0))
            choices[index] = copy
        case .liked:
            break
        }
        return true
    }

    private func accumulateUndo(playlistID: String, positions: [[String: Any]]) {
        if undoShownAt.map({ Date().timeIntervalSince($0) > 6 }) ?? true { undoBundle = [:] }
        undoBundle[playlistID, default: []] += positions
        undoShownAt = Date()
        let bundle = undoBundle
        toasts.show("Labels removed", style: .success) { [weak self] in self?.performUndo(bundle) }
        undoToastID = toasts.message?.id
    }

    private func performUndo(_ bundle: [String: [[String: Any]]]) {
        undoBundle = [:]
        undoShownAt = nil
        undoToastID = nil
        toasts.dismiss()
        for (playlistID, positions) in bundle {
            runner.enqueueInsert(playlistID: playlistID, positions: positions)
            if let index = choices.firstIndex(where: { $0.id == playlistID }),
               choices[index].membership.saving == nil, choices[index].membership.mark != .all {
                var copy = choices[index]
                _ = copy.membership.request(.add, needsDownload: songsHavePreviews)
                choices[index] = copy
            }
        }
        runner.drain()
    }

    private func recentPlaylists() -> [String] {
        // Use the core's recently played order for playlists the sheet hasn't edited.
        UserDefaults.standard.stringArray(forKey: Self.recentKey) ?? []
    }

    private func loadSongs(_ selection: PlaylistSelection, music: Music, core: NativeCore)
        async throws -> (source: PlaylistSheetSource, offline: Bool) {
        guard selection.songs.isEmpty, let collection = selection.collection, let kind = selection.kind else {
            if selection.songs.count <= 1 { return (PlaylistSheetSource(selection.songs), false) }
            let source = await Task.detached { PlaylistSheetSource(selection.songs) }.value
            return (source, false)
        }
        let id = (kind == "newAlbums" ? collection["browseId"] as? String : nil)
            ?? collection["id"] as? String ?? collection["value"] as? String ?? ""
        guard !id.isEmpty || kind == "liked" else { throw CocoaError(.fileReadCorruptFile) }
        if kind == "artists" {
            let rows = try await music.collectionSongs(kind, id: id)
            let source = await Task.detached { PlaylistSheetSource(rows) }.value
            return (source, false)
        }
        // Keep the core's offline flag when a collection falls back to its cached tracks.
        return try await Task.detached {
            let page: [String: Any]
            if kind == "liked" {
                page = decodeJSON(try core.browse(page: "Liked Songs", query: ""))
            } else {
                page = decodeJSON(try core.openCollection(kind: kind, id: id))
            }
            let rows = page["rows"] as? [[String: Any]] ?? []
            return (PlaylistSheetSource(rows), page["offline"] as? Bool == true)
        }.value
    }

    /// A single read resolves previews, their confirmed memberships and saved
    /// albums without downloading whole playlists or the recent jobs list.
    private func readMembership(core: NativeCore) async throws -> LabelMembershipRead {
        let originals = sourceSongs
        let resolved = runner.resolutions(for: selectionKey)
        return try await Task.detached {
            let rows = PlaylistSheetLogic.applying(resolved, to: originals)
            let text = try core.api(service: "fetch", endpoint: "library/label-membership", method: "POST",
                                    parameters: encodeJSON(LabelMembershipRead.request(rows)))
            guard let read = LabelMembershipRead(decodeJSON(text), previous: resolved) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return read
        }.value
    }

    private func apply(_ read: LabelMembershipRead, core: NativeCore, music: Music, sourceOffline: Bool) {
        sourceWasOffline = sourceOffline
        homesReliable = !sourceOffline
        savedAlbumIDs = read.savedAlbumIDs
        savedAlbumReliable = true
        runner.mergeResolvedPreviews(read.resolved)
        songs = PlaylistSheetLogic.applying(read.resolved, to: sourceSongs)
        songsHavePreviews = PlaylistSheetLogic.hasPreviews(songs)
        let previous = Dictionary(choices.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let pending = runner.pendingPreviews(selectionKey: selectionKey)
        var byID: [String: PlaylistChoice] = [:]
        var newIDs: [String] = []
        for row in PlaylistSheetLogic.ordered(read.playlists, recent: recentPlaylists()) {
            guard var choice = PlaylistChoice(row: row, selectionCount: songs.count),
                  byID[choice.id] == nil else { continue }
            if let previews = pending[choice.id] {
                let result = read.downloadResult(for: previews, in: row)
                choice.membership = PlaylistMembership(selectionCount: songs.count, songCount: choice.songCount,
                                                       contains: choice.contains, awaitingDownload: result == .waiting)
                if result != .waiting {
                    runner.forgetPendingPreviews(selectionKey: selectionKey, playlistID: choice.id)
                    if result == .arrived, music.core === core {
                        music.changes.send(.playlists(id: choice.id, deleted: false))
                    }
                }
            }
            byID[choice.id] = choice
            if previous[choice.id] == nil { newIDs.append(choice.id) }
        }
        let pendingCreateIDs = Set(runner.pendingCreates(selectionKey: selectionKey).map(\.playlistID))
        for choice in choices where pendingCreateIDs.contains(choice.id) { byID[choice.id] = choice }
        choices = (choices.map(\.id) + newIDs).compactMap { byID.removeValue(forKey: $0) }
        phase = sourceOffline ? .offline : .ready
        replayPendingIntents()
    }

    nonisolated private static func cachedChoices(core: NativeCore, songIDs: Set<String>) -> [[String: Any]] {
        let page = decodeJSON((try? core.cachedPage(page: "Playlists", query: "")) ?? "{}")
        let rows = page["rows"] as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard let id = row["id"] as? String, !id.isEmpty else { return nil }
            let entries = cachedPlaylistEntries(id, core: core)
            var choice = row
            choice["contains"] = songIDs.intersection(entries.compactMap { $0["id"] as? String }).count
            return choice
        }
    }

    nonisolated private static func cachedPlaylistEntries(_ id: String, core: NativeCore) -> [[String: Any]] {
        let copy = decodeJSON((try? core.cachedCollection(kind: "playlists", id: id)) ?? "{}")
        return copy["rows"] as? [[String: Any]] ?? []
    }
}
