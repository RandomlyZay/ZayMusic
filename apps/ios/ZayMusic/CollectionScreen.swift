import SwiftUI

struct CollectionScreen: View {
    @StateObject private var catalog: Catalog

    init(collection: CollectionRef? = nil) {
        _catalog = StateObject(wrappedValue: collection.map { Catalog(collection: $0) } ?? Catalog(page: "Liked Songs"))
    }

    var body: some View {
        Group {
            if catalog.rows.isEmpty && catalog.error != nil {
                CatalogPlaceholder(catalog: catalog)
            } else {
                List {
                    CollectionHero(catalog: catalog)
                    CatalogStatusRows(catalog: catalog)
                    if catalog.rows.isEmpty && (catalog.loading || !catalog.loaded) {
                        ProgressView().frame(maxWidth: .infinity).listRowSeparator(.hidden)
                    }
                    CatalogRows(catalog: catalog)
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle(catalog.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if catalog.collection?.kind == "playlists" || !catalog.playable.isEmpty {
                ToolbarItem(placement: .topBarTrailing) { CollectionActionsButton(catalog: catalog) }
            }
        }
        .catalogLifecycle(catalog)
    }
}

private struct CollectionHero: View {
    @EnvironmentObject private var music: Music
    @EnvironmentObject private var presenter: Presenter
    @Environment(\.presentationHost) private var host
    @ObservedObject var catalog: Catalog

    var heroSource: String { catalog.page == "Liked Songs" ? "liked" : catalog.context["kind"] as? String ?? "" }
    var heroSaved: Bool { present(catalog.context["starred"]) }

    var heroMeta: String {
        let context = catalog.context
        var parts: [String] = []
        for key in ["owner", "artist"] {
            if let value = context[key] as? String, !value.isEmpty, value != catalog.title { parts.append(value) }
        }
        if let year = context["year"] as? Int, year > 0 { parts.append(String(year)) }
        let count = catalog.rows.count
        let noun = catalog.kind == "albums" ? "album" : "song"
        var total = "\(count) \(noun)\(count == 1 ? "" : "s")"
        let seconds = (context["duration"] as? NSNumber)?.doubleValue ?? 0
        if catalog.kind == "songs", seconds > 0 { total += ", \(Int((seconds / 60).rounded())) min" }
        if catalog.loaded, catalog.error == nil { parts.append(total) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let context = catalog.context
        let source = heroSource
        return VStack(spacing: 14) {
            ArtworkView(item: source == "liked" ? ["name": "Liked Songs"] : context, kind: source == "liked" ? .liked : ArtKind(catalogKind: source), size: 220)
                .shadow(color: .black.opacity(0.5), radius: 20, y: 10)
            VStack(spacing: 4) {
                Text(catalog.title).font(.title2.bold()).multilineTextAlignment(.center)
                Text(heroMeta).font(.subheadline).foregroundStyle(.secondary)
            }
            HStack(spacing: 20) {
                if ["albums", "playlists", "genres", "liked"].contains(source) {
                    Button { music.downloadSongs(catalog.downloadable) } label: {
                        Image(systemName: "arrow.down.circle").font(.title2)
                    }
                    .accessibilityLabel("Download all")
                    .disabled(catalog.downloadable.isEmpty)
                }
                if source == "albums" {
                    Button { Task { await music.library(heroSaved ? "unsave" : "save", item: context, kind: "albums") } } label: {
                        Image(systemName: heroSaved ? "checkmark.circle.fill" : "plus.circle").font(.title2)
                            .foregroundStyle(heroSaved ? Theme.accent : Color.white)
                    }
                    .accessibilityLabel(heroSaved ? "Remove from Your Library" : "Save to Your Library")
                    .accessibilityIdentifier("album-save")
                }
                if source == "artists" {
                    Button(heroSaved ? "Following" : "Follow") {
                        Task { await music.library(heroSaved ? "unsave" : "save", item: context, kind: "artists") }
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .accessibilityHint(heroSaved ? "Unfollows this artist" : "Adds this artist to Your Library")
                    .accessibilityIdentifier("artist-follow")
                }
                if source == "newAlbums" {
                    Button { Task { await music.library("acquireAlbum", item: context, kind: "newAlbums") } } label: {
                        Label("Add to library", systemImage: "plus.circle")
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .accessibilityIdentifier("album-acquire")
                    Button { presenter.present(.playlist(PlaylistSelection(album: context)), from: host) } label: {
                        Image(systemName: "text.badge.plus").font(.title2)
                    }
                    .accessibilityLabel("Add album to playlist")
                    .accessibilityIdentifier("album-acquire-playlist")
                }
                Spacer()
                if catalog.kind == "songs" {
                    Button { music.shuffle("off", songs: catalog.playable, context: catalog.playContext) } label: {
                        Image(systemName: "shuffle").font(.title2)
                    }
                    .accessibilityLabel("Shuffle play")
                    .disabled(catalog.playable.isEmpty)
                    // Playlists and Liked Songs start shuffled; albums play from the first track.
                    Button { music.playCollection(catalog.playable, context: catalog.playContext) } label: {
                        Image(systemName: "play.fill")
                            .font(.title2)
                            .foregroundStyle(.black)
                            .frame(width: 56, height: 56)
                            .background(Theme.accent, in: Circle())
                    }
                    .accessibilityLabel("Play \(catalog.title)")
                    .disabled(catalog.playable.isEmpty)
                }
            }
            .buttonStyle(.borderless)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 8)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
    }

}
