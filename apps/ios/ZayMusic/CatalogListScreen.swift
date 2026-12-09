import SwiftUI

/// Browse lists opened from Search ("All albums", "All artists", "Songs", "Genres"). Each one
/// shows its saved copy first, refreshes behind it, and says plainly when it has nothing.
struct CatalogListScreen: View {
    @StateObject private var catalog: Catalog

    init(page: String) {
        _catalog = StateObject(wrappedValue: Catalog(page: page))
    }

    var body: some View {
        List {
            CatalogStatusRows(catalog: catalog)
            if catalog.rows.isEmpty && (catalog.loading || !catalog.loaded) {
                ProgressView().frame(maxWidth: .infinity).listRowSeparator(.hidden)
            }
            CatalogRows(catalog: catalog)
            if catalog.loaded, !catalog.loading, catalog.error == nil, catalog.rows.isEmpty {
                CatalogEmptyRow(state: catalogListEmptyState(page: catalog.page))
            }
        }
        .listStyle(.plain)
        .navigationTitle(catalog.title)
        .catalogLifecycle(catalog)
        .overlay { CatalogPlaceholder(catalog: catalog, showsEmpty: false) }
    }
}

struct CatalogRows: View {
    @EnvironmentObject private var music: Music
    @ObservedObject var catalog: Catalog
    var filteredRows: [[String: Any]]?
    var filteredSections: [[String: Any]]?
    var selectedIDs: Set<String>?
    var toggleSelection: ((String) -> Void)?

    private var rows: [[String: Any]] { filteredRows ?? catalog.rows }
    private var sections: [CatalogSection] {
        CatalogSection.make(filteredSections ?? catalog.sections, rowCount: rows.count)
    }

    var body: some View {
        let groups = sections
        ForEach(groups) { section in
            Section {
                ForEach(CatalogRow.entries(Array(rows[section.range]), kind: catalog.kind, startingAt: section.range.lowerBound)) { entry in
                    row(entry, in: groups.map(\.range))
                }
            } header: {
                if !section.title.isEmpty { Text(section.title).font(.title3.bold()).foregroundStyle(.primary).textCase(nil) }
            }
        }
    }

    private func row(_ entry: CatalogRow, in ranges: [Range<Int>]) -> AnyView {
        let item = entry.value
        let kind = entry.id.kind
        if kind != "songs" {
            return AnyView(CollectionRow(item: item, kind: kind, page: catalog.page))
        }
        let id = entry.id.item
        let source = catalog.collection
        let context = SongMenu.Context(page: catalog.page, playlistCount: source?.kind == "playlists" ? rows.count : nil, collection: source)
        let onAlbum = source?.kind == "albums" || source?.kind == "newAlbums"
        let trackNumber = onAlbum ? ((item["track"] as? Int).flatMap { $0 > 0 ? $0 : nil } ?? entry.index + 1) : nil
        return AnyView(SongRow(song: item, context: context, selected: selectedIDs.map { $0.contains(id) }, trackNumber: trackNumber) {
            if let toggleSelection { toggleSelection(id) }
            else { music.playRows(rows, sections: ranges, at: entry.index, context: catalog.playContext) }
        })
    }
}

/// A browse list with nothing to show: one specific sentence instead of "Nothing here yet".
private struct CatalogEmptyRow: View {
    let state: ListEmptyState

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(state.title).font(.headline)
            Text(state.message).font(.subheadline).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
        .listRowSeparator(.hidden)
    }
}

struct CatalogStatusRows: View {
    @ObservedObject var catalog: Catalog
    var hasContent = false

    var body: some View {
        if catalog.offline {
            Label("Offline · showing saved library", systemImage: "icloud.slash")
                .font(.subheadline).foregroundStyle(.orange).listRowSeparator(.hidden)
        }
        if let error = catalog.error, hasContent || !catalog.rows.isEmpty {
            Button { Task { await catalog.refresh() } } label: {
                Label(error, systemImage: "arrow.clockwise")
                    .font(.subheadline).foregroundStyle(.orange)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Retries loading this screen")
            .accessibilityIdentifier("catalog-error")
            .listRowSeparator(.hidden)
        }
    }
}

struct CatalogPlaceholder: View {
    @ObservedObject var catalog: Catalog
    var hasContent = false
    var showsEmpty = true
    var connectionWarning: String?

    var body: some View {
        if catalog.rows.isEmpty {
            if let error = catalog.error, !hasContent {
                ContentUnavailableView {
                    Label("Could not load", systemImage: "exclamationmark.triangle")
                        .accessibilityIdentifier("catalog-error")
                } description: {
                    Text(connectionWarning ?? error)
                } actions: {
                    Button("Retry") { Task { await catalog.refresh() } }
                    if connectionWarning != nil {
                        NavigationLink("Connection settings", value: Route.connection)
                            .accessibilityIdentifier("connection-warning")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(uiColor: .systemBackground))
            } else if !hasContent {
                if catalog.loading || !catalog.loaded { ProgressView() }
                else if showsEmpty && !catalog.offline { ContentUnavailableView("Nothing here yet", systemImage: "music.note.list") }
            }
        }
    }
}

private struct CatalogLifecycle: ViewModifier {
    @EnvironmentObject private var music: Music
    let catalog: Catalog

    func body(content: Content) -> some View {
        content
            .task {
                catalog.connect(to: music)
                await catalog.load()
            }
            .refreshable { await catalog.refresh() }
    }
}

extension View {
    func catalogLifecycle(_ catalog: Catalog) -> some View { modifier(CatalogLifecycle(catalog: catalog)) }
}
