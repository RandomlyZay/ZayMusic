import SwiftUI

struct CollectionHero: View {
    @ObservedObject var catalog: Catalog
    let entries: [CatalogRow]
    let editOrder: () -> Void

    private var metadata: String {
        let context = catalog.context
        var parts = ["owner", "artist"].compactMap { context[$0] as? String }
            .filter { !$0.isEmpty && $0 != catalog.title }
        if let year = context["year"] as? Int, year > 0 { parts.append(String(year)) }
        if catalog.hasCollectionCopy {
            let artist = catalog.collectionKind == "artists"
            let count = artist ? catalog.artistAlbums.count + catalog.artistSingles.count : catalog.rows.count
            let noun = artist ? "release" : "song"
            parts.append("\(count) \(noun)\(count == 1 ? "" : "s")")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ArtworkView(item: catalog.collectionKind == "liked" ? ["name": catalog.title] : catalog.context,
                        kind: ArtKind(catalogKind: catalog.collectionKind), size: 220)
                .frame(maxWidth: .infinity)
            VStack(alignment: .leading, spacing: 4) {
                Text(catalog.title).font(.title2.bold()).lineLimit(3)
                    .accessibilityAddTraits(.isHeader)
                if !metadata.isEmpty {
                    Text(metadata).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            CollectionHeroActions(catalog: catalog, entries: entries, editOrder: editOrder)
        }
        .padding(.top, 8)
        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
        .listRowSeparator(.hidden)
    }
}

private struct CollectionHeroActions: View {
    let catalog: Catalog
    let entries: [CatalogRow]
    let editOrder: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                secondary
                Spacer(minLength: 4)
                playback
            }
            VStack(alignment: .leading, spacing: 4) {
                secondary
                HStack {
                    Spacer(minLength: 0)
                    playback
                }
            }
        }
        .buttonStyle(.borderless)
    }

    private var secondary: some View {
        HStack(spacing: 4) {
            if catalog.collectionKind != "newAlbums" {
                CollectionDownloadToggle(songs: catalog.collectionTracks, offline: catalog.offline)
            }
            CollectionLibraryActions(kind: catalog.collectionKind, item: catalog.context)
            if catalog.showsCollectionActions {
                CollectionPageMenu(catalog: catalog, editOrder: editOrder, identifier: "collection-header-actions")
            }
        }
    }

    private var playback: some View {
        CollectionPlaybackButtons(title: catalog.title, kind: catalog.collectionKind, context: catalog.playContext,
                                  songs: catalog.collectionKind == "artists" ? catalog.collectionTracks : entries.map(\.value))
    }
}

private struct CollectionLibraryActions: View {
    @EnvironmentObject private var music: Music
    @EnvironmentObject private var presenter: Presenter
    @Environment(\.presentationHost) private var host
    let kind: String
    let item: [String: Any]

    private var saved: Bool { present(item["starred"]) }

    var body: some View {
        switch kind {
        case "albums":
            Button(action: toggleSaved) {
                Image(systemName: saved ? "checkmark.circle.fill" : "plus.circle")
                    .font(.title2)
                    .foregroundStyle(saved ? Theme.accent : Color.primary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(saved ? "Remove from Your Library" : "Save to Your Library")
            .accessibilityIdentifier("album-save")
        case "artists":
            Button(action: toggleSaved) {
                Text(saved ? "Following" : "Follow").font(.subheadline.weight(.semibold))
                    .foregroundStyle(saved ? Theme.accent : Color.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.quaternary, in: Capsule())
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityHint(saved ? "Unfollows this artist" : "Adds this artist to Your Library")
            .accessibilityIdentifier("artist-follow")
        case "newAlbums":
            Button {
                Task { await music.library("acquireAlbum", item: item, kind: kind) }
            } label: {
                Image(systemName: "plus.circle").font(.title2)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Add to library")
            .accessibilityIdentifier("album-acquire")
            Button { presenter.present(.playlist(PlaylistSelection(album: item)), from: host) } label: {
                Image(systemName: "text.badge.plus").font(.title2)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Add album to playlist")
            .accessibilityIdentifier("album-acquire-playlist")
        default:
            EmptyView()
        }
    }

    private func toggleSaved() {
        Task { await music.library(saved ? "unsave" : "save", item: item, kind: kind) }
    }
}

private struct CollectionPlaybackButtons: View {
    @EnvironmentObject private var music: Music
    let title: String
    let kind: String
    let context: [String: Any]
    let songs: [[String: Any]]

    private var current: Bool { music.isPlayingFrom(context) }
    private var shouldPause: Bool { current && music.playing }

    var body: some View {
        HStack(spacing: 8) {
            if ["albums", "artists", "newAlbums"].contains(kind) {
                Button { music.shuffle("off", songs: songs, context: context) } label: {
                    Image(systemName: "shuffle").font(.title2)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Shuffle play")
                .disabled(songs.isEmpty)
            }
            Button(action: playOrPause) {
                Image(systemName: shouldPause ? "pause.fill" : "play.fill")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.black)
                    .frame(width: 56, height: 56)
                    .background(Theme.accent, in: Circle())
                    .opacity(songs.isEmpty && !shouldPause ? 0.45 : 1)
            }
            .accessibilityLabel(shouldPause ? "Pause \(title)" : "Play \(title)")
            .accessibilityIdentifier("collection-play")
            .disabled(songs.isEmpty && !shouldPause)
        }
    }

    private func playOrPause() {
        if shouldPause {
            music.pause()
        } else if current, let id = music.currentSong["id"] as? String,
                  songs.contains(where: { $0["id"] as? String == id }) {
            music.resume()
        } else if kind == "artists" {
            music.playDisplayedCollectionTracks(songs, at: 0, context: context)
        } else {
            music.playCollection(songs, context: context)
        }
    }
}

struct CollectionPageMenu: View {
    @EnvironmentObject private var music: Music
    @ObservedObject var catalog: Catalog
    let editOrder: () -> Void
    let identifier: String

    var body: some View {
        Menu {
            let kind = catalog.collectionKind
            if ["liked", "genres"].contains(kind) || (kind == "playlists" && !catalog.ownsPlaylist) {
                Button { music.enqueue(catalog.collectionTracks, last: false) } label: {
                    Label("Play next", systemImage: "text.line.first.and.arrowtriangle.forward")
                }
                .disabled(catalog.collectionTracks.isEmpty)
                Button { music.enqueue(catalog.collectionTracks, last: true) } label: {
                    Label("Add to queue", systemImage: "text.append")
                }
                .disabled(catalog.collectionTracks.isEmpty)
            } else {
                CollectionMenu(item: catalog.context, kind: kind)
            }
            if catalog.ownsPlaylist && !catalog.offline && !catalog.rows.isEmpty {
                Button(action: editOrder) { Label("Edit order", systemImage: "line.3.horizontal") }
            }
            if !catalog.collectionTracks.isEmpty {
                Button { music.shuffle("sparse", songs: catalog.collectionTracks, context: catalog.playContext) } label: {
                    Label("Shuffle with new songs", systemImage: "sparkles")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.title3)
                .foregroundStyle(.primary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Collection actions")
        .accessibilityIdentifier(identifier)
    }
}

private struct CollectionDownloadToggle: View {
    @EnvironmentObject private var marks: DownloadStates
    @EnvironmentObject private var music: Music
    @State private var confirmingRemoval = false
    @State private var updating = false
    let songs: [[String: Any]]
    let offline: Bool

    private var state: CollectionDownload { collectionDownload(songs, marks: marks.marks) }

    private var label: String {
        switch state {
        case .none: return "Download all"
        case .active: return "Stop downloads"
        case .ready: return "Remove downloads"
        }
    }

    private var progressLabel: String {
        if case .active(let progress) = state { return progress.formatted(.percent.precision(.fractionLength(0))) }
        if state == .ready { return "Downloaded" }
        return ""
    }

    var body: some View {
        Button(action: toggle) {
            icon
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                .accessibilityHidden(true)
        }
        .accessibilityLabel(label)
        .accessibilityValue(progressLabel)
        .accessibilityIdentifier("collection-download")
        .disabled(updating || downloadableRows(songs).isEmpty || (offline && state == .none))
        .confirmationDialog("Remove downloads?", isPresented: $confirmingRemoval, titleVisibility: .visible) {
            Button("Remove downloads", role: .destructive) { updateDownloads(remove: true) }
        } message: {
            Text("This removes the offline copies from this iPhone.")
        }
    }

    @ViewBuilder private var icon: some View {
        switch state {
        case .none:
            Image(systemName: "arrow.down.circle").font(.title2).foregroundStyle(.secondary)
        case .active(let progress):
            Gauge(value: progress) {
                EmptyView()
            } currentValueLabel: {
                Image(systemName: "stop.fill").font(.system(size: 9))
            }
            .gaugeStyle(.accessoryCircularCapacity)
            .tint(Theme.accent)
            .scaleEffect(0.64)
            .frame(width: 28, height: 28)
        case .ready:
            Image(systemName: "arrow.down.circle.fill").font(.title2).foregroundStyle(Theme.accent)
        }
    }

    private func toggle() {
        switch state {
        case .none: music.downloadSongs(downloadableRows(songs).filter { marks.mark($0)?.ready != true })
        case .active: updateDownloads(remove: false)
        case .ready: confirmingRemoval = true
        }
    }

    private func updateDownloads(remove: Bool) {
        guard let downloads = music.downloads else { return }
        let ids = Set(downloadableRows(songs).compactMap { song -> String? in
            guard let mark = marks.mark(song), remove ? mark.ready : mark.active else { return nil }
            return song["id"] as? String
        })
        guard !ids.isEmpty else { return }
        updating = true
        Task {
            var failed = false
            for id in ids {
                do {
                    if remove { try await downloads.remove(id) }
                    else { try await downloads.cancel(id) }
                } catch { failed = true }
            }
            updating = false
            if failed { music.toasts.show("Some downloads could not be updated.", style: .error) }
            else { music.toasts.show(remove ? "Downloads removed" : "Downloads stopped", style: .success) }
        }
    }
}
