import SwiftUI
import UIKit

struct PlaylistSelection: Identifiable {
    let id = UUID()
    let songs: [[String: Any]]
    let title: String?
    let collection: [String: Any]?
    let kind: String?

    init(song: [String: Any]) { self.init(songs: [song]) }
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
    @State private var removal: PlaylistChoice?
    let selection: PlaylistSelection

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Add to playlist")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", action: { dismiss() }) } }
        }
        .presentationDetents([.medium, .large], selection: $detent)
        .toastOverlay()
        .environmentObject(model.toasts)
        .task { await model.load(selection, music: music) }
        .task(id: model.hasPendingDownloads) {
            guard model.hasPendingDownloads else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                await model.refreshDownloads(music: music)
            }
        }
        .onChange(of: model.phase) { _, phase in
            guard !choseInitialDetent, phase == .ready || phase == .offline else { return }
            choseInitialDetent = true
            if model.choices.count > 8 { detent = .large }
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
        .alert("New playlist", isPresented: $naming) {
            TextField("New playlist name", text: $playlistName)
            Button("Create") {
                query = ""
                model.create(name: playlistName, music: music)
            }
                .disabled(playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        }
        .alert(removalTitle, isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), presenting: removal) { choice in
            Button("Remove", role: .destructive) { model.edit(.remove, id: choice.id, music: music) }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var removalTitle: String {
        guard let removal else { return "Remove songs?" }
        return "Remove \(playlistSongCount(removal.membership.selectionCount)) from \(removal.name)?"
    }

    private var visibleChoices: [PlaylistChoice] {
        let filter = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return filter.isEmpty ? model.choices : model.choices.filter { $0.name.localizedStandardContains(filter) }
    }

    private var list: some View {
        List {
            Section {
                PlaylistSelectionHeader(selection: selection, count: model.songCount)
            }
            Section {
                NewPlaylistRow(creating: model.creating) {
                    playlistName = ""
                    naming = true
                }
                .disabled(!model.canCreate)
            }
            PlaylistPickerStatus(phase: model.phase, hasPlaylists: !model.choices.isEmpty,
                                 hasMatches: !visibleChoices.isEmpty, songCount: model.songCount) {
                Task { await model.load(selection, music: music) }
            }
            ForEach(visibleChoices) { choice in
                AnyView(PlaylistChoiceRow(choice: choice, needsDownload: model.needsDownload,
                                          disabled: !model.canEdit) {
                    let edit = choice.membership.requestedEdit
                    if edit == .remove && choice.membership.selectionCount > 1 {
                        removal = choice
                    } else {
                        model.edit(edit, id: choice.id, music: music)
                    }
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
                                 prompt: "Search playlists")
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
    let creating: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: "plus")
                    .font(.title3.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .background(Theme.elevated, in: RoundedRectangle(cornerRadius: 4))
                    .accessibilityHidden(true)
                Text("New playlist").fontWeight(.semibold)
                Spacer()
                if creating { ProgressView().accessibilityLabel("Creating playlist") }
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
    let retry: () -> Void

    var body: some View {
        switch phase {
        case .loading:
            ProgressView("Loading playlists…")
                .frame(maxWidth: .infinity, minHeight: 44)
        case .offline:
            HStack {
                Label("Offline", systemImage: "wifi.slash")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Retry", action: retry)
                    .buttonStyle(.borderless)
                    .frame(minHeight: 44)
            }
        case .failed(let message):
            ContentUnavailableView {
                Label("Could not load playlists", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Retry", action: retry).frame(minHeight: 44)
            }
        case .ready:
            if songCount == 0 {
                Text("No songs to add").foregroundStyle(.secondary)
            } else if !hasPlaylists {
                Text("No playlists yet").foregroundStyle(.secondary)
            } else if !hasMatches {
                Text("No matching playlists").foregroundStyle(.secondary)
            }
        }
    }
}

private struct PlaylistChoiceRow: View {
    let choice: PlaylistChoice
    let needsDownload: Bool
    let disabled: Bool
    let action: () -> Void

    private var membership: PlaylistMembership { choice.membership }
    private var adding: Bool { membership.blocksEditing(needsDownload: needsDownload) }
    private var count: String { playlistSongCount(membership.songCount) }
    private var mark: (symbol: String, color: Color, description: String) {
        switch membership.mark {
        case .none: return ("circle", .secondary, "Not in playlist")
        case .some: return ("minus.circle.fill", .secondary, "Some songs in playlist")
        case .all: return ("checkmark.circle.fill", Theme.accent, "In playlist")
        }
    }
    private var pendingNote: String {
        membership.selectionCount == 1
            ? "Adding… You can remove it after it downloads."
            : "Adding… You can remove these songs after they download."
    }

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
                Image(systemName: mark.symbol)
                    .font(.title2)
                    .foregroundStyle(mark.color)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled || adding)
        .accessibilityRepresentation {
            Toggle(choice.name, isOn: Binding(get: { membership.mark == .all }, set: { _ in action() }))
                .disabled(disabled || adding)
                .accessibilityIdentifier("playlist-choice-\(choice.id)")
                .accessibilityValue(adding ? "\(count), \(pendingNote)" : "\(count), \(mark.description)")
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

@MainActor private final class PlaylistPickerModel: ObservableObject {
    enum Phase: Equatable { case loading, ready, offline, failed(String) }

    @Published private(set) var phase: Phase = .loading
    @Published private(set) var choices: [PlaylistChoice] = []
    @Published private(set) var songCount: Int?
    @Published private(set) var creating = false
    @Published private(set) var createdID: String?
    let toasts = Toasts()

    private var sourceSongs: [[String: Any]] = []
    private var songs: [[String: Any]] = []
    private var resolvedPreviews: [String: String] = [:]
    private var sourceWasOffline = false
    private var loading = false
    private var revision = 0

    // The job API has no list of pending playlist targets. Keep accepted requests
    // visible when the same selection is reopened during this app session.
    private static weak var pendingCore: NativeCore?
    private static var pending: [[String]: [String: Set<String>]] = [:]
    private static let recentKey = "playlistPickerRecentPlaylists"

    var canEdit: Bool { phase == .ready && !songs.isEmpty }
    var canCreate: Bool { canEdit && !creating }
    var hasPendingDownloads: Bool { choices.contains { $0.membership.awaitingDownload } }
    var needsDownload: Bool { songs.contains { ($0["id"] as? String)?.hasPrefix("yt:") == true } }

    func load(_ selection: PlaylistSelection, music: Music) async {
        guard !loading, !hasWrites else { return }
        guard let core = music.core else {
            phase = .failed("Check your server connection and try again.")
            return
        }
        loading = true
        phase = .loading
        defer { loading = false }
        if Self.pendingCore !== core {
            Self.pendingCore = core
            Self.pending = [:]
        }
        do {
            let source = try await loadSongs(selection, music: music, core: core)
            guard !Task.isCancelled else { return }
            sourceSongs = Self.uniqueSongs(source.songs)
            songCount = sourceSongs.count
            songs = Self.applying(resolvedPreviews, to: sourceSongs)
            if choices.isEmpty {
                let songIDs = Set(songs.compactMap { $0["id"] as? String })
                let cached = await Task.detached { Self.cachedChoices(core: core, songIDs: songIDs) }.value
                guard !Task.isCancelled else { return }
                if !cached.isEmpty {
                    let pending = Self.pending[selectionKey] ?? [:]
                    choices = ordered(cached).compactMap { row in
                        PlaylistChoice(row: row, selectionCount: songIDs.count,
                                       awaitingDownload: (row["id"] as? String).flatMap { pending[$0] } != nil)
                    }
                }
            }
            let read = try await readMembership(core: core)
            guard !Task.isCancelled else { return }
            apply(read, core: core, music: music, sourceOffline: source.offline)
        } catch {
            if !Task.isCancelled { phase = .failed("Check your server connection and try again.") }
        }
    }

    func refreshDownloads(music: Music) async {
        guard !loading, !hasWrites, let core = music.core, hasPendingDownloads else { return }
        let before = revision
        do {
            let read = try await readMembership(core: core)
            guard before == revision, !loading, !Task.isCancelled, music.core === core else { return }
            apply(read, core: core, music: music, sourceOffline: sourceWasOffline)
        } catch {
            guard before == revision, !loading, !Task.isCancelled, music.core === core else { return }
            phase = .offline
        }
    }

    func edit(_ edit: PlaylistMembership.Edit, id: String, music: Music) {
        guard canEdit, let core = music.core, let index = choices.firstIndex(where: { $0.id == id }) else { return }
        let membership = choices[index].membership
        let needsDownload = self.needsDownload
        guard !membership.blocksEditing(needsDownload: needsDownload), membership.requestedEdit == edit else { return }
        let next = choices[index].membership.request(edit, needsDownload: needsDownload)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        guard let next else { return }
        revision += 1
        let payload = songs
        // An unstructured task owns the save even if the presentation disappears.
        Task { await save(next, id: id, songs: payload, core: core, music: music) }
    }

    func create(name: String, music: Music) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, canCreate, let core = music.core else { return }
        creating = true
        revision += 1
        let payload = songs
        Task {
            defer {
                revision += 1
                creating = false
            }
            do {
                let response = try await Self.command(["op": "create", "name": name, "songs": payload], core: core)
                var row = response["playlist"] as? [String: Any] ?? [:]
                let queued = response["queued"] as? Int ?? 0
                let warning = response["warning"] as? String
                let libraryCount = payload.filter(isLibrarySong).count
                row["name"] = row["name"] ?? name
                row["songCount"] = row["songCount"] ?? libraryCount
                row["contains"] = libraryCount
                guard let choice = PlaylistChoice(row: row, selectionCount: payload.count, awaitingDownload: queued > 0) else {
                    if music.core === core { music.changes.send(.playlists(id: "", deleted: false)) }
                    toasts.show("Playlist created. Reopen this sheet to find it.", style: .error)
                    return
                }
                choices.removeAll { $0.id == choice.id }
                choices.insert(choice, at: 0)
                createdID = choice.id
                remember(choice.id, core: core, previews: queued > 0 ? Self.previewIDs(payload) : [])
                announceSave(choice.id, core: core, music: music, queued: queued > 0)
                if let warning, !warning.isEmpty { toasts.show(warning, style: .error) }
                else { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
            } catch {
                markOfflineIfUnreachable(error)
                toasts.show("Could not create the playlist. Try again.", style: .error)
            }
        }
    }

    private var hasWrites: Bool { creating || choices.contains { $0.membership.saving != nil } }
    private var selectionKey: [String] { sourceSongs.compactMap { $0["id"] as? String }.sorted() }
    private func save(_ first: PlaylistMembership.Edit, id: String, songs: [[String: Any]],
                      core: NativeCore, music: Music) async {
        var next: PlaylistMembership.Edit? = first
        while let edit = next {
            let write: PlaylistMembership.Result
            do {
                switch edit {
                case .add:
                    let result = try await Self.command(["op": "addMissing", "id": id, "songs": songs], core: core)
                    guard let added = result["added"] as? Int, let queued = result["queued"] as? Int else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    write = .added(count: added, queued: queued)
                    remember(id, core: core, previews: queued > 0 ? Self.previewIDs(songs) : [])
                    announceSave(id, core: core, music: music, queued: queued > 0)
                case .remove:
                    let result = try await Self.command(["op": "removeSongs", "id": id,
                                                         "songIds": songs.compactMap { $0["id"] as? String }], core: core)
                    guard let removed = result["removed"] as? [[String: Any]] else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    write = .removed(count: removed.count)
                    remember(id, core: core)
                    announceSave(id, core: core, music: music, queued: false)
                }
            } catch {
                markOfflineIfUnreachable(error)
                write = .failed
                toasts.show(edit == .add ? "Could not add to the playlist. Try again."
                            : "Could not remove from the playlist. Try again.", style: .error)
            }
            revision += 1
            guard let index = choices.firstIndex(where: { $0.id == id }) else { return }
            next = choices[index].membership.finish(write)
        }
    }

    private func markOfflineIfUnreachable(_ error: Error) {
        guard case CoreError.Failure(let message) = error, message == "Server unreachable" else { return }
        phase = .offline
    }

    private func announceSave(_ id: String, core: NativeCore, music: Music, queued: Bool) {
        guard music.core === core else { return }
        music.changes.send(.playlists(id: id, deleted: false))
        if queued { music.changes.send(.management) }
    }

    private func remember(_ id: String, core: NativeCore, previews: Set<String> = []) {
        guard Self.pendingCore === core else { return }
        if previews.isEmpty { forgetPending(id, core: core) }
        else { Self.pending[selectionKey, default: [:]][id] = previews }
        let recent = UserDefaults.standard.stringArray(forKey: Self.recentKey) ?? []
        UserDefaults.standard.set(Array(([id] + recent.filter { $0 != id }).prefix(50)), forKey: Self.recentKey)
    }

    private func forgetPending(_ id: String, core: NativeCore) {
        guard Self.pendingCore === core else { return }
        Self.pending[selectionKey]?.removeValue(forKey: id)
        if Self.pending[selectionKey]?.isEmpty == true { Self.pending[selectionKey] = nil }
    }

    private func ordered(_ rows: [[String: Any]]) -> [[String: Any]] {
        // Use the core's recently played order for playlists the sheet hasn't edited.
        let recent = UserDefaults.standard.stringArray(forKey: Self.recentKey) ?? []
        return rows.enumerated().sorted { first, second in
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
    }

    private func readMembership(core: NativeCore) async throws -> MembershipRead {
        let originals = sourceSongs
        let previous = resolvedPreviews
        let pending = Self.pending[selectionKey] ?? [:]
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
                    } else if status == "failed" || status == "cancelled" {
                        failed.insert(key)
                    }
                }
            }
            let songs = Self.applying(resolved, to: originals)
            let value = decodeJSON(try core.playlistMembership(songsJson: encodeJSON(songs)))
            guard let playlists = value["playlists"] as? [[String: Any]] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let offline = value["offline"] as? Bool == true
            var downloads: [String: PlaylistMembership.DownloadResult] = [:]
            if !offline {
                for (id, previewIDs) in pending {
                    let libraryIDs = previewIDs.compactMap { resolved[$0] }
                    if libraryIDs.count == previewIDs.count {
                        // The job being done only means the song is in the library. ZayFetch
                        // attaches it to playlists separately, so confirm the actual entries.
                        let entries = Self.cachedPlaylistEntries(id, core: core)
                        let entryIDs = Set(entries.compactMap { $0["id"] as? String })
                        if Set(libraryIDs).isSubset(of: entryIDs) { downloads[id] = .arrived; continue }
                    }
                    if !previewIDs.isDisjoint(with: failed) { downloads[id] = .failed }
                }
            }
            return MembershipRead(songs: songs, playlists: playlists, offline: offline,
                                  resolved: resolved, downloads: downloads)
        }.value
    }

    private func apply(_ read: MembershipRead, core: NativeCore, music: Music, sourceOffline: Bool) {
        sourceWasOffline = sourceOffline
        let previous = Dictionary(choices.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let pending = Self.pending[selectionKey] ?? [:]
        var byID: [String: PlaylistChoice] = [:]
        var newIDs: [String] = []
        var downloadFailed = false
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
                        forgetPending(choice.id, core: core)
                        if result == .failed && choice.membership.mark != .all { downloadFailed = true }
                        else { announceSave(choice.id, core: core, music: music, queued: false) }
                    }
                }
            }
            byID[choice.id] = choice
            if previous[choice.id] == nil { newIDs.append(choice.id) }
        }
        choices = (choices.map(\.id) + newIDs).compactMap { byID.removeValue(forKey: $0) }
        songs = read.songs
        resolvedPreviews = read.resolved
        phase = read.offline || sourceOffline ? .offline : .ready
        if downloadFailed { toasts.show("A song could not be downloaded. Tap the playlist to try again.", style: .error) }
    }

    nonisolated private static func command(_ command: [String: Any], core: NativeCore) async throws -> [String: Any] {
        let json = encodeJSON(command)
        return try await Task.detached { decodeJSON(try core.playlistCommand(command: json)) }.value
    }

    nonisolated private static func uniqueSongs(_ songs: [[String: Any]]) -> [[String: Any]] {
        var seen: Set<String> = []
        return playableRows(songs).filter { row in
            guard let id = row["id"] as? String, !id.isEmpty else { return false }
            return seen.insert(id).inserted
        }
    }

    nonisolated private static func previewIDs(_ songs: [[String: Any]]) -> Set<String> {
        Set(songs.compactMap { $0["id"] as? String }.filter { $0.hasPrefix("yt:") })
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
