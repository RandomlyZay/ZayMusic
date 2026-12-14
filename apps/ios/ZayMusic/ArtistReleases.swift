import SwiftUI

/// One horizontal artist shelf. Every tap and menu uses the row's own kind,
/// so remote `newAlbums` and local `albums` stay distinct.
struct ArtistReleaseShelfSection: View {
    @ObservedObject var catalog: Catalog
    let shelf: ArtistReleaseShelf
    private let limit = 8

    private var releases: [[String: Any]] {
        artistReleaseRows(shelf == .albums ? catalog.artistAlbums : catalog.artistSingles)
    }

    var body: some View {
        if !releases.isEmpty {
            let rows = CatalogRow.entries(Array(releases.prefix(limit)), kind: shelf.fallbackKind)
            VStack(alignment: .leading, spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        shelfTitle
                        Spacer()
                        seeAll
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        shelfTitle
                        seeAll
                    }
                }
                .padding(.horizontal, 16)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 16) {
                        ForEach(rows) { entry in
                            CollectionCard(item: entry.value, kind: entry.id.kind,
                                           subtitle: artistReleaseSubtitle(entry.value, shelf: shelf),
                                           page: catalog.page)
                        }
                    }
                    .scrollTargetLayout()
                }
                .contentMargins(.horizontal, 16, for: .scrollContent)
                .scrollTargetBehavior(.viewAligned)
            }
            .listRowInsets(EdgeInsets(top: 12, leading: 0, bottom: 12, trailing: 0))
            .listRowSeparator(.hidden)
        }
    }

    private var shelfTitle: some View {
        Text(shelf.title)
            .font(.title2.bold())
            .foregroundStyle(.primary)
            .accessibilityAddTraits(.isHeader)
    }

    private var seeAll: some View {
        NavigationLink {
            AnyView(ArtistDiscographyScreen(catalog: catalog, shelf: shelf))
        } label: {
            Text("See all")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("See all \(shelf.title)")
        .accessibilityIdentifier("artist-see-all-\(shelf.rawValue)")
    }
}

/// The complete discography of one kind in provider order, in a native lazy List
/// that keeps observing the catalog while the page is open.
struct ArtistDiscographyScreen: View {
    @ObservedObject var catalog: Catalog
    let shelf: ArtistReleaseShelf
    @State private var query = ""

    private var releases: [[String: Any]] {
        artistReleaseRows(shelf == .albums ? catalog.artistAlbums : catalog.artistSingles)
    }

    private var visible: [[String: Any]] {
        filteredArtistReleases(releases, query: query)
    }

    private var searching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var waitsForReleases: Bool {
        catalog.extra["artistReleasesPending"] as? Bool == true
            || catalog.extra["artistReleasesFailed"] as? Bool == true
            || (catalog.loading && releases.isEmpty)
    }

    var body: some View {
        let entries = CatalogRow.entries(visible, kind: shelf.fallbackKind)
        List {
            ForEach(entries) { entry in
                ArtistReleaseRow(item: entry.value, kind: entry.id.kind,
                                 subtitle: artistReleaseSubtitle(entry.value, shelf: shelf),
                                 page: catalog.page)
            }
            if entries.isEmpty && (searching || !waitsForReleases) {
                ArtistDiscographyEmptyRow(shelf: shelf, searching: searching)
            }
            ArtistReleasesStatusRow(catalog: catalog)
        }
        .listStyle(.plain)
        .navigationTitle(shelf.title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Find releases")
    }
}

private struct ArtistReleaseRow: View {
    @EnvironmentObject private var router: Router
    @Environment(\.dynamicTypeSize) private var typeSize
    let item: [String: Any]
    let kind: String
    let subtitle: String
    let page: String

    var body: some View {
        Button { router.openCollection(kind, row: item) } label: {
            HStack(spacing: 12) {
                ArtworkView(item: item, kind: ArtKind(catalogKind: kind), size: 48)
                VStack(alignment: .leading, spacing: 3) {
                    Text(rowTitle(item)).font(.body).foregroundStyle(.primary)
                    Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                }
                .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { CollectionMenu(item: item, kind: kind, page: page) }
        .accessibilityIdentifier("row-\(item["id"] as? String ?? "unknown")")
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
    }
}

private struct ArtistDiscographyEmptyRow: View {
    let shelf: ArtistReleaseShelf
    var searching = false

    private var message: String {
        if searching { return shelf == .albums ? "No matching albums" : "No matching singles or EPs" }
        return shelf == .albums ? "No albums yet" : "No singles or EPs yet"
    }

    var body: some View {
        Text(message)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 44)
            .listRowSeparator(.hidden)
            .accessibilityIdentifier("artist-discography-empty")
    }
}

/// Streaming releases arrive after the page: a quiet progress row, then a small
/// retry that keeps every result already on screen.
struct ArtistReleasesStatusRow: View {
    @ObservedObject var catalog: Catalog

    @ViewBuilder var body: some View {
        if catalog.extra["artistReleasesPending"] as? Bool == true {
            HStack(spacing: 8) {
                ProgressView()
                Text("Loading releases…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Loading releases")
            .accessibilityIdentifier("artist-releases-pending")
            .listRowSeparator(.hidden)
        } else if catalog.extra["artistReleasesFailed"] as? Bool == true {
            HStack(spacing: 8) {
                Text("Couldn’t load all releases")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button("Retry") { Task { await catalog.refresh() } }
                    .font(.subheadline.weight(.semibold))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    .accessibilityLabel("Retry loading releases")
                    .accessibilityIdentifier("artist-releases-retry")
            }
            .frame(minHeight: 44)
            .listRowSeparator(.hidden)
        }
    }
}
