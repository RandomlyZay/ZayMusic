import SwiftUI

struct CollectionHero: View {
    @ObservedObject var catalog: Catalog
    let songs: [[String: Any]]
    let editOrder: () -> Void

    private var metadata: String {
        let context = catalog.context
        var parts = ["artist"].compactMap { context[$0] as? String }
            .filter { !$0.isEmpty && $0 != catalog.title }
        if let year = context["year"] as? Int, year > 0 { parts.append(String(year)) }
        if catalog.hasCollectionCopy {
            let count = catalog.rows.count
            parts.append("\(count) song\(count == 1 ? "" : "s")")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ArtworkView(item: catalog.collectionKind == "liked" ? ["name": catalog.title] : catalog.context,
                        kind: ArtKind(catalogKind: catalog.collectionKind), size: ["playlists", "liked"].contains(catalog.collectionKind) ? 136 : 204)
                .frame(maxWidth: .infinity)
            VStack(alignment: .leading, spacing: 4) {
                Text(catalog.title).font(.title2.bold()).lineLimit(3)
                    .accessibilityAddTraits(.isHeader)
                if !metadata.isEmpty {
                    Text(metadata).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            CollectionHeroActions(catalog: catalog, songs: songs, editOrder: editOrder)
        }
        .padding(.top, 8)
        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
        .listRowSeparator(.hidden)
    }
}

struct CollectionHeroActions: View {
    @ObservedObject var catalog: Catalog
    let songs: [[String: Any]]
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
            CollectionLibraryActions(catalog: catalog)
            if catalog.collectionKind == "artists" {
                ArtistRadioMenu(catalog: catalog)
            }
            if catalog.showsCollectionActions {
                CollectionPageMenu(catalog: catalog, editOrder: editOrder)
            }
        }
    }

    private var playback: some View {
        CollectionPlaybackButtons(title: catalog.title, kind: catalog.collectionKind, context: catalog.playContext,
                                  songs: songs)
    }
}

private struct CollectionLibraryActions: View {
    @Environment(Music.self) private var music
    @EnvironmentObject private var presenter: Presenter
    @Environment(\.presentationHost) private var host
    @ObservedObject var catalog: Catalog
    private var kind: String { catalog.collectionKind }
    private var item: [String: Any] { catalog.context }

    @State private var saving = false
    @State private var pendingFollow: Bool?
    private var saved: Bool { present(item["starred"]) }

    var body: some View {
        switch kind {
        case "albums", "newAlbums":
            Button(action: toggleSaved) {
                Group {
                    if saving { ProgressView() }
                    else {
                        Image(systemName: saved ? "bookmark.fill" : "bookmark")
                            .font(.title2)
                            .foregroundStyle(saved ? Theme.accent : Color.primary)
                    }
                }
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(saved ? "Remove saved album" : "Save album")
            .disabled(saving)
            .accessibilityIdentifier("album-save")
            Button {
                let tracks = catalog.offline ? [] : catalog.collectionTracks
                let selection = PlaylistSelection(collection: item, kind: kind, loadedSongs: tracks)
                presenter.present(.playlist(selection), from: host)
            } label: {
                Image(systemName: saved ? "checkmark.circle.fill" : "plus.circle")
                    .font(.title2)
                    .foregroundStyle(saved ? Theme.accent : Color.primary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Label all songs")
            .accessibilityValue(saved ? "Album saved" : "Album not saved")
            .accessibilityIdentifier("album-acquire-playlist")
        case "artists":
            let following = pendingFollow ?? saved
            Button(action: toggleSaved) {
                Text(following ? "Following" : "Follow").font(.subheadline.weight(.semibold))
                    .foregroundStyle(following ? Theme.accent : Color.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.quaternary, in: Capsule())
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityHint(following ? "Unfollows this artist" : "Adds this artist to Your Library")
            .accessibilityIdentifier("artist-follow")
            .disabled(saving)
        default:
            EmptyView()
        }
    }

    private func toggleSaved() {
        guard !saving else { return }
        let wasSaved = saved
        if kind == "artists" { pendingFollow = !wasSaved }
        saving = true
        Task {
            defer { saving = false; pendingFollow = nil }
            await music.updateBookmark(item, kind: kind, saved: wasSaved)
        }
    }
}

private struct CollectionPlaybackButtons: View {
    @Environment(Music.self) private var music
    let title: String
    let kind: String
    let context: [String: Any]
    let songs: [[String: Any]]

    private var shuffled: Bool { ["playlists", "liked"].contains(kind) }
    private var current: Bool { music.isPlayingFrom(context) }
    private var shouldPause: Bool { current && music.playing }
    private var activeArtistSession: Bool { current && ArtistRadioAction(context: music.playContext) != nil }
    private var canPlay: Bool { !songs.isEmpty || shouldPause || activeArtistSession }

    var body: some View {
        HStack(spacing: 8) {
            if kind == "artists" {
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
                Image(systemName: shouldPause ? "pause.fill" : (!current && shuffled ? "shuffle" : "play.fill"))
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.black)
                    .frame(width: 56, height: 56)
                    .background(Theme.accent, in: Circle())
                    .opacity(canPlay ? 1 : 0.45)
            }
            .accessibilityLabel(shouldPause ? "Pause \(title)" : (!current && shuffled ? "Shuffle \(title)" : "Play \(title)"))
            .accessibilityIdentifier("collection-play")
            .disabled(!canPlay)
        }
    }

    private func playOrPause() {
        if shouldPause {
            music.pause()
        } else if current, let id = music.currentSong["id"] as? String,
                  activeArtistSession || songs.contains(where: { $0["id"] as? String == id }) {
            music.resume()
        } else {
            music.playCollection(songs, context: context)
        }
    }
}

private struct CollectionPageMenu: View {
    @ObservedObject var catalog: Catalog
    let editOrder: () -> Void

    var body: some View {
        Menu {
            CollectionMenu(item: catalog.collectionKind == "liked" ? catalog.playContext : catalog.context, kind: catalog.collectionKind,
                           songs: catalog.collectionTracks, offline: catalog.offline)
            if catalog.ownsPlaylist && !catalog.offline && !catalog.rows.isEmpty {
                Button(action: editOrder) { Label("Edit order", systemImage: "line.3.horizontal") }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.title3)
                .foregroundStyle(.primary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Collection actions")
        .accessibilityIdentifier("collection-actions")
    }
}
