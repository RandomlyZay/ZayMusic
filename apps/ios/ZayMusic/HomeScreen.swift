import SwiftUI

/// Spotify-style Home: a greeting, recent shortcuts, then horizontal shelves from the core.
struct HomeScreen: View {
    @EnvironmentObject private var music: Music
    @EnvironmentObject private var router: Router
    @StateObject private var catalog = Catalog(page: "Home")

    private var shortcuts: [[String: Any]] { catalog.recentContexts }
    private var shelves: [HomeShelf] { homeShelves(catalog.extra) }
    private var hasContent: Bool { !shortcuts.isEmpty || !shelves.isEmpty }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                HomeStatusBanner(catalog: catalog, hasContent: hasContent)
                if !shortcuts.isEmpty { HomeShortcuts(items: shortcuts) }
                ForEach(shelves) { shelf in
                    HomeShelfSection(shelf: shelf)
                }
            }
            .padding(.vertical, 8)
        }
        .navigationTitle(homeGreeting(hour: Calendar.current.component(.hour, from: Date())))
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { HomeSettingsButton() }
        }
        .catalogLifecycle(catalog)
        .overlay { HomePlaceholder(catalog: catalog, hasContent: hasContent) }
    }
}

/// Opened from Home; Settings no longer takes a tab.
private struct HomeSettingsButton: View {
    @EnvironmentObject private var music: Music
    @EnvironmentObject private var router: Router

    var body: some View {
        Button { router.open(.settings) } label: {
            Image(systemName: "gearshape")
                .foregroundStyle(.primary)
                .overlay(alignment: .topTrailing) {
                    if music.attentionCount > 0 { AttentionBadge(count: music.attentionCount).offset(x: 8, y: -6) }
                }
        }
        .accessibilityLabel("Settings")
        .accessibilityValue(music.attentionCount > 0 ? "\(music.attentionCount) need attention" : "")
        .accessibilityIdentifier("open-settings")
    }
}

private struct AttentionBadge: View {
    let count: Int

    var body: some View {
        Text(count, format: .number)
            .font(.caption2.bold().monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 4)
            .background(.red, in: Capsule())
            .accessibilityHidden(true)
    }
}

/// Offline and retry notes sit above the shelves instead of replacing them.
private struct HomeStatusBanner: View {
    @ObservedObject var catalog: Catalog
    let hasContent: Bool

    var body: some View {
        if catalog.offline, hasContent {
            Label("Offline · showing saved music", systemImage: "icloud.slash")
                .font(.subheadline)
                .foregroundStyle(.orange)
                .padding(.horizontal, 16)
        }
        if let error = catalog.error, hasContent {
            Button { Task { await catalog.refresh() } } label: {
                Label(error, systemImage: "arrow.clockwise")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .accessibilityHint("Retries loading Home")
            .accessibilityIdentifier("catalog-error")
        }
    }
}

/// Spotify-style Home shortcuts to the collections played most recently.
private struct HomeShortcuts: View {
    let items: [[String: Any]]

    private let columns = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]

    var body: some View {
        LazyVGrid(columns: columns, spacing: 8) {
            ForEach(CatalogRow.entries(Array(items.prefix(8)), kind: "contexts")) { entry in
                HomeShortcutTile(item: entry.value)
            }
        }
        .padding(.horizontal, 16)
    }
}

private struct HomeShortcutTile: View {
    @EnvironmentObject private var music: Music
    @EnvironmentObject private var router: Router
    let item: [String: Any]

    private var source: String { item["kind"] as? String ?? "playlists" }
    private var id: String { item["id"] as? String ?? "unknown" }
    private var current: Bool { music.isPlayingFrom(item) }

    var body: some View {
        HStack(spacing: 0) {
            Button { router.openCollection(source, row: item) } label: {
                HStack(spacing: 8) {
                    ArtworkView(item: source == "liked" ? ["name": "Liked Songs"] : item,
                                kind: source == "liked" ? .liked : ArtKind(catalogKind: source), size: 56)
                    Text(rowTitle(item))
                        .font(.footnote.weight(.semibold))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(rowTitle(item))
            .accessibilityIdentifier("shortcut-\(id)")
            Button { music.playShortcut(item) } label: {
                ZStack {
                    if current {
                        PlayingIndicator().font(.footnote.weight(.bold))
                    } else {
                        Image(systemName: "play.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.black)
                    }
                }
                .frame(width: 32, height: 32)
                .background(current ? Color.white.opacity(0.14) : Theme.accent, in: Circle())
                .frame(width: 44, height: 56)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(current ? "Restart \(rowTitle(item))" : "Play \(rowTitle(item))")
            .accessibilityValue(current ? "Now playing" : "")
            .accessibilityIdentifier("shortcut-play-\(id)")
        }
        .background(Theme.elevated, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

private struct HomeShelfSection: View {
    let shelf: HomeShelf

    var body: some View {
        if shelf.kind == "songs" {
            HomeSongShelf(shelf: shelf)
        } else {
            HomeCollectionShelf(shelf: shelf)
        }
    }
}

/// Collection shelves: 150 pt art cards, round for artists, with the shared menu on long press and "…".
private struct HomeCollectionShelf: View {
    let shelf: HomeShelf

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HomeShelfHeader(title: shelf.title)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(CatalogRow.entries(shelf.items, kind: "contexts")) { entry in
                        HomeCollectionCard(item: entry.value, kind: entry.id.kind)
                    }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.horizontal, 16, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
        }
    }
}

private struct HomeCollectionCard: View {
    let item: [String: Any]
    let kind: String

    private var id: String { item["id"] as? String ?? "unknown" }
    /// Liked Songs opens its own page and has nothing for the collection menu.
    private var showsMenu: Bool { ["albums", "artists", "newAlbums", "playlists"].contains(kind) }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            CollectionCard(item: item, kind: kind, size: 150)
            if showsMenu {
                Menu {
                    CollectionMenu(item: item, kind: kind, page: "Home")
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(.black.opacity(0.45), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("More for \(rowTitle(item))")
                .accessibilityIdentifier("card-menu-\(id)")
                .padding(2)
            }
        }
        .frame(width: 150, alignment: .leading)
    }
}

/// Songs in horizontal pages of three rows; a tap plays the shelf from that song.
private struct HomeSongShelf: View {
    let shelf: HomeShelf

    private var rows: [CatalogRow] { CatalogRow.entries(shelf.items, kind: "songs") }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HomeShelfHeader(title: shelf.title)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(Array(homeSongPages(rows.count).enumerated()), id: \.offset) { pair in
                        HomeSongPage(items: shelf.items, page: Array(rows[pair.element]))
                            .containerRelativeFrame(.horizontal) { length, _ in length * 0.9 }
                    }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.horizontal, 16, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
        }
    }
}

private struct HomeSongPage: View {
    @EnvironmentObject private var music: Music
    let items: [[String: Any]]
    let page: [CatalogRow]

    var body: some View {
        VStack(spacing: 4) {
            ForEach(page) { entry in
                SongRow(song: entry.value, context: SongMenu.Context(page: "Home")) {
                    music.playRows(items, sections: [items.indices], at: entry.index, context: [:])
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.trailing, 8)
    }
}

private struct HomeShelfHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.title2.bold())
            .padding(.horizontal, 16)
            .accessibilityAddTraits(.isHeader)
    }
}

/// First load, failure and the first-run empty state; cached shelves stay visible behind them.
private struct HomePlaceholder: View {
    @ObservedObject var catalog: Catalog
    let hasContent: Bool
    @EnvironmentObject private var router: Router

    var body: some View {
        if hasContent {
            EmptyView()
        } else if let error = catalog.error {
            ContentUnavailableView {
                Label("Could not load", systemImage: "exclamationmark.triangle")
                    .accessibilityIdentifier("catalog-error")
            } description: {
                Text(error)
            } actions: {
                Button("Retry") { Task { await catalog.refresh() } }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(uiColor: .systemBackground))
        } else if catalog.loading || !catalog.loaded {
            ProgressView()
        } else if catalog.offline {
            ContentUnavailableView {
                Label("You're offline", systemImage: "icloud.slash")
            } description: {
                Text("Connect to your server to load Home.")
            } actions: {
                Button("Retry") { Task { await catalog.refresh() } }
            }
        } else {
            ContentUnavailableView {
                Label("Find something to play", systemImage: "music.note")
            } description: {
                Text("Playlists, albums and songs you play will show up here.")
            } actions: {
                Button("Search") { router.select(.search) }
                    .accessibilityIdentifier("home-search")
            }
        }
    }
}
