import SwiftUI

struct PlaylistSelection: Identifiable {
    let id = UUID()
    let songs: [[String: Any]]
    let title: String?
    let collection: [String: Any]?
    let kind: String?

    private(set) var likeAfterFiling = false

    init(song: [String: Any], likeAfterFiling: Bool = false) {
        self.init(songs: [song])
        self.likeAfterFiling = likeAfterFiling
    }
    init(songs: [[String: Any]]) { self.init(songs: songs, title: nil) }
    init(songs: [[String: Any]], title: String?) {
        self.songs = songs
        self.title = title
        collection = nil
        kind = nil
    }
    init(album: [String: Any]) { self.init(collection: album, kind: "newAlbums") }
    init(collection: [String: Any], kind: String) {
        songs = []
        title = nil
        self.collection = collection
        self.kind = kind
    }
}

struct PlaylistPickerSheet: View {
    @EnvironmentObject private var music: Music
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
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                await model.refreshDownloads(music: music)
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
        selection.songs.count == 1 ? selection.songs.first : nil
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
                if let subtitle, !subtitle.isEmpty {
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
    private var adding: Bool { membership.awaitingDownload }
    private var count: String { playlistSongCount(membership.songCount) }
    private var indicator: (symbol: String, color: Color, description: String) {
        switch mark {
        case .none: return ("circle", .secondary, "Not with this label")
        case .some: return ("minus.circle.fill", .secondary, "Some songs with this label")
        case .all: return ("checkmark.circle.fill", Theme.accent, "With this label")
        }
    }
    // Only reached for acknowledged, durable preview jobs still downloading;
    // an in-flight save flips the checkmark without this note.
    private var pendingNote: String { "Downloading…" }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                ArtworkView(item: choice.artwork, kind: .playlist, size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(choice.name).fontWeight(.medium).lineLimit(2)
                    Text(count).font(.subheadline).foregroundStyle(.secondary)
                    if adding { Text(pendingNote).font(.footnote).foregroundStyle(.secondary) }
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
        .buttonStyle(.plain)
        .disabled(disabled || adding)
        .accessibilityRepresentation {
            Toggle(choice.name, isOn: Binding(get: { mark == .all }, set: { _ in action() }))
                .disabled(disabled || adding)
                .accessibilityIdentifier("playlist-choice-\(choice.id)")
                .accessibilityValue(adding ? "\(count), \(pendingNote)" : "\(count), \(indicator.description)")
        }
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
    private var songs: [[String: Any]] = []
    private var sourceWasOffline = false
    private weak var loadedCore: NativeCore?
    private weak var loadedMusic: Music?
    /// Set when the server answered the legacy membership read fresh, which
    /// proves the one-round-trip endpoint is absent; later reads skip it
    /// instead of burdening a failing network on every retry.
    private var legacyMembershipCoreID: ObjectIdentifier?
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
    private var hasPreviews: Bool { songs.contains { !isLibrarySong($0) } }

    var confirmationChoice: PlaylistChoice? {
        guard let confirmationChoiceID else { return nil }
        return choices.first { $0.id == confirmationChoiceID }
    }

    func mark(_ choice: PlaylistChoice) -> PlaylistMembership.Mark {
        choices.first { $0.id == choice.id }?.membership.mark ?? choice.membership.mark
    }

    func canToggle(_ choice: PlaylistChoice, selection: PlaylistSelection) -> Bool {
        guard canInteract, !choice.membership.blocksEditing(needsDownload: hasPreviews),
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
        loadedMusic = music
        activeSelection = selection
        runner.attach(music: music)
        runner.onEvent = { [weak self] event in self?.handle(event) ?? false }
        loading = true
        if choices.isEmpty { phase = .loading }
        defer { loading = false }
        do {
            let source = try await loadSongs(selection, music: music, core: core)
            guard !Task.isCancelled, music.core === core else { return }
            sourceSongs = Self.uniqueSongs(source.songs)
            songCount = sourceSongs.count
            songs = Self.applying(runner.resolvedPreviews, to: sourceSongs)
            if choices.isEmpty {
                let songIDList = songs.compactMap { $0["id"] as? String }
                let songIDs = Set(songIDList)
                // Ready immediately from the synced in-memory catalog when one
                // exists; the on-disk cache is only the no-catalog fallback.
                // Reliability flags stay unset until the fresh read lands, so
                // the ask-before-last-removal guard keeps asking meanwhile.
                if let seed = music.librarySync.labelSeed(forSongIDs: songIDList) {
                    savedAlbumIDs = seed.albumIDs
                    let pending = runner.pendingPreviews(selectionKey: selectionKey)
                    choices = ordered(seed.rows).compactMap { row in
                        PlaylistChoice(row: row, selectionCount: songIDs.count,
                                       awaitingDownload: (row["id"] as? String).flatMap { pending[$0] } != nil)
                    }
                    phase = .ready
                    replayPendingIntents()
                } else {
                    let cached = await Task.detached { Self.cachedChoices(core: core, songIDs: songIDs) }.value
                    guard !Task.isCancelled, music.core === core else { return }
                    if !cached.isEmpty {
                        let pending = runner.pendingPreviews(selectionKey: selectionKey)
                        choices = ordered(cached).compactMap { row in
                            PlaylistChoice(row: row, selectionCount: songIDs.count,
                                           awaitingDownload: (row["id"] as? String).flatMap { pending[$0] } != nil)
                        }
                        phase = .ready
                        replayPendingIntents()
                    }
                }
            }
            let before = revision
            let read = try await readMembership(core: core, pending: runner.pendingPreviews(selectionKey: selectionKey),
                                                resolved: runner.resolvedPreviews, needsSavedAlbums: true,
                                                preferLegacy: legacyMembershipCoreID == ObjectIdentifier(core))
            // A tap (or runner event) during the read bumped the revision:
            // the reply is stale for this sheet and must not clobber it.
            guard before == revision, !Task.isCancelled, music.core === core else { return }
            if read.usedLegacy, !read.offline { legacyMembershipCoreID = ObjectIdentifier(core) }
            runner.mergeResolvedPreviews(read.resolved)
            apply(read, core: core, music: music, sourceOffline: source.offline)
        } catch {
            if !Task.isCancelled, music.core === core { phase = .offline }
        }
    }

    func refreshDownloads(music: Music) async {
        guard !loading, let core = music.core, core === loadedCore, hasPendingDownloads else { return }
        let before = revision
        do {
            let read = try await readMembership(core: core, pending: runner.pendingPreviews(selectionKey: selectionKey),
                                                resolved: runner.resolvedPreviews, needsSavedAlbums: false,
                                                preferLegacy: legacyMembershipCoreID == ObjectIdentifier(core))
            guard before == revision, !loading, !Task.isCancelled, music.core === core else { return }
            if read.usedLegacy, !read.offline { legacyMembershipCoreID = ObjectIdentifier(core) }
            runner.mergeResolvedPreviews(read.resolved)
            apply(read, core: core, music: music, sourceOffline: sourceWasOffline)
        } catch {
            guard before == revision, !loading, !Task.isCancelled, music.core === core else { return }
            phase = .offline
        }
    }

    /// The sheet is gone: pending queue work continues in the runner, and a
    /// still-visible Undo moves to the app-level toast so it stays tappable.
    func detach(music: Music) {
        runner.onEvent = nil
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
        if edit == .remove, needsLastLabelConfirmation(choiceID: choice.id) {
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
        // Unchecking a new label whose create has not started cancels both.
        if edit == .remove, runner.cancelUnstartedCreate(tempID: id) {
            choices.remove(at: index)
            if createdID == id { createdID = nil }
            revision += 1
            return
        }
        guard !choices[index].membership.blocksEditing(needsDownload: hasPreviews) else { return }
        var copy = choices[index]
        let started = copy.membership.request(edit, needsDownload: hasPreviews)
        guard started != nil || copy.membership.saving != nil else { return }
        choices[index] = copy
        revision += 1
        switch edit {
        case .add:
            runner.enqueueAdd(playlistID: id, songs: songs, selectionKey: selectionKey)
            if activeSelection?.likeAfterFiling == true, let song = songs.first {
                runner.enqueueLike(song: song, selectionKey: selectionKey)
            }
        case .remove:
            runner.enqueueRemove(playlistID: id, songIDs: songs.compactMap { $0["id"] as? String }, selectionKey: selectionKey)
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
        _ = choice.membership.request(.add, needsDownload: hasPreviews)
        revision += 1
        choices.insert(choice, at: 0)
        createdID = tempID
        runner.enqueueCreate(tempID: tempID, name: name, selectionKey: selectionKey)
        runner.enqueueAdd(playlistID: tempID, songs: songs, selectionKey: selectionKey)
        if activeSelection?.likeAfterFiling == true, let song = songs.first {
            runner.enqueueLike(song: song, selectionKey: selectionKey)
        }
        runner.drain()
    }

    private var selectionKey: [String] { sourceSongs.compactMap { $0["id"] as? String }.sorted() }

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
            _ = copy.membership.request(edit, needsDownload: hasPreviews)
            choices[index] = copy
        }
    }

    private func handle(_ event: PlaylistLabelOutboxRunner.Event) -> Bool {
        switch event {
        case .added(let op, _, _), .removed(let op, _, _), .inserted(let op, _), .liked(let op):
            guard op.selectionKey == selectionKey else { return false }
        case .created: break
        }
        revision += 1
        switch event {
        case .created(let tempID, let realID, let name):
            loadedMusic?.librarySync.noteCreatedLabel(id: realID, name: name)
            guard let index = choices.firstIndex(where: { $0.id == tempID }) else { return true }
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
            // Confirmed library songs join the in-memory sets now; queued
            // previews are not members until their arrival is confirmed.
            loadedMusic?.librarySync.noteConfirmedLabelEdit(playlistID: op.playlistID,
                                                            songIDs: op.songIDs.filter { !$0.hasPrefix("yt:") },
                                                            added: true)
            guard let index = choices.firstIndex(where: { $0.id == op.playlistID }) else { return true }
            var copy = choices[index]
            _ = copy.membership.finish(.added(count: count, queued: queued))
            choices[index] = copy
        case .removed(let op, let positions, let removedIDs):
            let gone = removedIDs.isEmpty ? positions.compactMap { $0["songId"] as? String } : removedIDs
            loadedMusic?.librarySync.noteConfirmedLabelEdit(playlistID: op.playlistID, songIDs: gone, added: false)
            if let index = choices.firstIndex(where: { $0.id == op.playlistID }) {
                var copy = choices[index]
                _ = copy.membership.finish(.removed(count: positions.count))
                choices[index] = copy
            }
            if !positions.isEmpty { accumulateUndo(playlistID: op.playlistID, positions: positions) }
        case .inserted(let op, let restored):
            loadedMusic?.librarySync.noteConfirmedLabelEdit(playlistID: op.playlistID, songIDs: op.songIDs, added: true)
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
                _ = copy.membership.request(.add, needsDownload: hasPreviews)
                choices[index] = copy
            }
        }
        runner.drain()
    }

    private func ordered(_ rows: [[String: Any]]) -> [[String: Any]] {
        // Use the core's recently played order for playlists the sheet hasn't edited.
        let recent = UserDefaults.standard.stringArray(forKey: Self.recentKey) ?? []
        // Source playlists are managed separately from regular saves.
        return rows.filter { !isListenSource($0) }.enumerated().sorted { first, second in
            let a = recent.firstIndex(of: first.element["id"] as? String ?? "") ?? Int.max
            let b = recent.firstIndex(of: second.element["id"] as? String ?? "") ?? Int.max
            return a == b ? first.offset < second.offset : a < b
        }.map(\.element)
    }

    private func loadSongs(_ selection: PlaylistSelection, music: Music, core: NativeCore)
        async throws -> (songs: [[String: Any]], offline: Bool) {
        guard let collection = selection.collection, let kind = selection.kind else { return (selection.songs, false) }
        let id = (kind == "newAlbums" ? collection["browseId"] as? String : nil)
            ?? collection["id"] as? String ?? collection["value"] as? String ?? ""
        guard !id.isEmpty || kind == "liked" else { throw CocoaError(.fileReadCorruptFile) }
        if kind == "artists" { return (try await music.collectionSongs(kind, id: id), false) }
        // Keep the core's offline flag when a collection falls back to its cached tracks.
        let page = try await Task.detached {
            if kind == "liked" { return decodeJSON(try core.browse(page: "Liked Songs", query: "")) }
            return decodeJSON(try core.openCollection(kind: kind, id: id))
        }.value
        return (page["rows"] as? [[String: Any]] ?? [], page["offline"] as? Bool == true)
    }

    private struct MembershipRead {
        let songs: [[String: Any]]
        let playlists: [[String: Any]]
        let offline: Bool
        let resolved: [String: String]
        let downloads: [String: PlaylistMembership.DownloadResult]
        let savedAlbumIDs: Set<String>?
        let savedAlbumReliable: Bool
        let usedLegacy: Bool
    }

    /// One round-trip for regular selections: `library/label-membership`
    /// returns the summaries, distinct `matchedIds` and saved albums in a
    /// single POST. Previews still resolve through the jobs list first, and
    /// the legacy per-playlist read remains only as a fallback for servers
    /// without the endpoint. Arrival is confirmed via matched IDs, never
    /// assumed from a finished job.
    private func readMembership(core: NativeCore, pending: [String: Set<String>],
                                resolved previous: [String: String], needsSavedAlbums: Bool,
                                preferLegacy: Bool) async throws -> MembershipRead {
        let originals = sourceSongs
        return try await Task.detached {
            let previews = originals.filter { !isLibrarySong($0) }
            var resolved = previous
            var failed: Set<String> = []
            if !previews.isEmpty,
               let text = try? core.api(service: "fetch", endpoint: "jobs", method: "GET", parameters: "{\"limit\":200}"),
               let jobs = decodeJSON(text)["jobs"] as? [[String: Any]] {
                for song in previews {
                    guard let key = song["id"] as? String, let job = Self.matchingJob(song, in: jobs) else { continue }
                    let status = job["status"] as? String
                    if status == "done" {
                        if resolved[key] == nil { resolved[key] = Self.libraryID(for: song, job: job, core: core) }
                    } else if (status == "failed" && job["stage"] as? String != "retry_wait") || status == "cancelled" {
                        failed.insert(key)
                    }
                }
            }
            let songs = Self.applying(resolved, to: originals)
            let songIDs = OfflineLibrary.distinctIDs(songs.compactMap { $0["id"] as? String })
            var playlists: [[String: Any]]?
            var offline = false
            var usedLegacy = false
            var matchedByID: [String: Set<String>] = [:]
            var saved: (ids: Set<String>, reliable: Bool)?
            if !preferLegacy,
               let text = try? core.api(service: "fetch", endpoint: "library/label-membership",
                                        method: "POST", parameters: encodeJSON(["songIds": songIDs])) {
                let value = decodeJSON(text)
                if let rows = value["playlists"] as? [[String: Any]] {
                    offline = value["offline"] as? Bool == true
                    playlists = rows.map { row in
                        guard let id = row["id"] as? String, !id.isEmpty,
                              let matched = row["matchedIds"] as? [String] else { return row }
                        let distinct = Set(OfflineLibrary.distinctIDs(matched))
                        matchedByID[id] = distinct
                        var copy = row
                        copy["contains"] = distinct.count
                        return copy
                    }
                    if let ids = value["savedAlbumIds"] as? [String] { saved = (Set(ids), true) }
                }
            }
            if playlists == nil {
                let value = decodeJSON(try core.playlistMembership(songsJson: encodeJSON(songs)))
                guard let rows = value["playlists"] as? [[String: Any]] else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                playlists = rows
                offline = value["offline"] as? Bool == true
                usedLegacy = true
            }
            var downloads: [String: PlaylistMembership.DownloadResult] = [:]
            if !offline {
                for (id, previewIDs) in pending {
                    let libraryIDs = previewIDs.compactMap { resolved[$0] }
                    if libraryIDs.count == previewIDs.count {
                        // The job being done only means the song is in the library. ZayFetch
                        // attaches it to playlists separately, so confirm the actual
                        // membership: matched IDs when the server sent them, else entries.
                        if let matched = matchedByID[id] {
                            if OfflineLibrary.downloadArrived(matchedIDs: Array(matched),
                                                              requiredIDs: Set(libraryIDs)) {
                                downloads[id] = .arrived
                                continue
                            }
                        } else {
                            let entries = Self.cachedPlaylistEntries(id, core: core)
                            let entryIDs = Set(entries.compactMap { $0["id"] as? String })
                            if Set(libraryIDs).isSubset(of: entryIDs) { downloads[id] = .arrived; continue }
                        }
                    }
                    if !previewIDs.isDisjoint(with: failed) { downloads[id] = .failed }
                }
            }
            if needsSavedAlbums, saved == nil { saved = Self.savedAlbums(core: core) }
            return MembershipRead(songs: songs, playlists: playlists ?? [], offline: offline,
                                  resolved: resolved, downloads: downloads,
                                  savedAlbumIDs: saved?.ids, savedAlbumReliable: saved?.reliable ?? false,
                                  usedLegacy: usedLegacy)
        }.value
    }

    private func apply(_ read: MembershipRead, core: NativeCore, music: Music, sourceOffline: Bool) {
        sourceWasOffline = sourceOffline
        homesReliable = !read.offline && !sourceOffline
        if let ids = read.savedAlbumIDs {
            savedAlbumIDs = ids
            savedAlbumReliable = read.savedAlbumReliable
        }
        let previous = Dictionary(choices.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let pending = runner.pendingPreviews(selectionKey: selectionKey)
        var byID: [String: PlaylistChoice] = [:]
        var newIDs: [String] = []
        for row in ordered(read.playlists) {
            guard var choice = PlaylistChoice(row: row, selectionCount: read.songs.count),
                  byID[choice.id] == nil else { continue }
            if pending[choice.id] != nil {
                choice.membership = PlaylistMembership(selectionCount: read.songs.count, songCount: choice.songCount,
                                                       contains: choice.contains, awaitingDownload: true)
                if read.offline {
                    if let old = previous[choice.id]?.membership { choice.membership = old }
                } else {
                    let result = read.downloads[choice.id] ?? .waiting
                    choice.membership.refresh(selectionCount: read.songs.count, songCount: choice.songCount,
                                              contains: choice.contains, download: result)
                    if !choice.membership.awaitingDownload {
                        runner.forgetPendingPreviews(selectionKey: selectionKey, playlistID: choice.id)
                        if result != .failed && music.core === core { music.changes.send(.playlists(id: choice.id, deleted: false)) }
                    }
                }
            }
            byID[choice.id] = choice
            if previous[choice.id] == nil { newIDs.append(choice.id) }
        }
        let pendingCreateIDs = Set(runner.pendingCreates(selectionKey: selectionKey).map(\.playlistID))
        for choice in choices where pendingCreateIDs.contains(choice.id) { byID[choice.id] = choice }
        choices = (choices.map(\.id) + newIDs).compactMap { byID.removeValue(forKey: $0) }
        songs = read.songs
        phase = read.offline || sourceOffline ? .offline : .ready
        replayPendingIntents()
    }

    nonisolated private static func savedAlbums(core: NativeCore) -> (ids: Set<String>, reliable: Bool) {
        func ids(_ text: String) -> Set<String> {
            Set((decodeJSON(text)["rows"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String })
        }
        if let text = try? core.browse(page: "Albums", query: "") {
            // `browse` answers fresh from the server, or flags its cached
            // answer offline; only the fresh answer proves a saved album.
            return (ids(text), decodeJSON(text)["offline"] as? Bool != true)
        }
        if let text = try? core.cachedPage(page: "Albums", query: "") { return (ids(text), false) }
        return ([], false)
    }

    nonisolated private static func uniqueSongs(_ songs: [[String: Any]]) -> [[String: Any]] {
        var seen: Set<String> = []
        return playableRows(songs).filter { row in
            guard let id = row["id"] as? String, !id.isEmpty else { return false }
            return seen.insert(id).inserted
        }
    }

    nonisolated private static func applying(_ resolved: [String: String], to songs: [[String: Any]]) -> [[String: Any]] {
        uniqueSongs(songs.map { song in
            guard let key = song["id"] as? String, let id = resolved[key] else { return song }
            var resolvedSong = song
            resolvedSong["id"] = id
            return resolvedSong
        })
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

    nonisolated private static func matchingJob(_ song: [String: Any], in jobs: [[String: Any]]) -> [String: Any]? {
        let video = String((song["id"] as? String ?? "").dropFirst(3))
        // ZayFetch can reuse a job with the same title and artist from another video.
        let title = recordingText(song["title"])
        let artist = recordingText(song["artist"])
        let matches = jobs.filter { job in
            if job["videoId"] as? String == video { return true }
            guard !title.isEmpty, !artist.isEmpty else { return false }
            let tags = job["overrides"] as? [String: Any] ?? [:]
            return recordingText(tags["title"]) == title && recordingText(tags["artist"]) == artist
        }
        return matches.first { ["queued", "running"].contains($0["status"] as? String ?? "") }
            ?? matches.first { $0["status"] as? String == "done" }
            ?? matches.first { $0["videoId"] as? String == video }
    }

    nonisolated private static func libraryID(for song: [String: Any], job: [String: Any], core: NativeCore) -> String? {
        let result = job["result"] as? [String: Any] ?? [:]
        if let id = result["songId"] as? String, !id.isEmpty { return id }
        // A finished job can precede the library scan. As on the server, look
        // for the same recording, retaining only an unambiguous match.
        let tags = job["overrides"] as? [String: Any] ?? [:]
        let title = tags["title"] as? String ?? song["title"] as? String ?? ""
        let artist = tags["artist"] as? String ?? song["artist"] as? String ?? ""
        let duration = song["duration"] as? Double ?? 0
        guard !title.isEmpty, !artist.isEmpty,
              let text = try? core.api(service: "rest", endpoint: "search3", method: "GET",
                                       parameters: encodeJSON(["query": "\(artist) \(title)", "songCount": 25,
                                                                "artistCount": 0, "albumCount": 0])),
              let search = decodeJSON(text)["searchResult3"] as? [String: Any] else { return nil }
        let entries = search["song"] as? [[String: Any]] ?? (search["song"] as? [String: Any]).map { [$0] } ?? []
        let expectedTitle = recordingText(title)
        let expectedArtist = recordingText(artist)
        let matches = entries.filter { row in
            let runtime = row["duration"] as? Double ?? 0
            return recordingText(row["title"]) == expectedTitle && recordingText(row["artist"]) == expectedArtist
                && (duration == 0 || runtime == 0 || abs(duration - runtime) <= 25)
        }
        guard matches.count == 1, let id = matches.first?["id"] as? String, !id.isEmpty else { return nil }
        return id
    }

    nonisolated private static func recordingText(_ value: Any?) -> String {
        (value as? String ?? "").precomposedStringWithCompatibilityMapping
            .folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
