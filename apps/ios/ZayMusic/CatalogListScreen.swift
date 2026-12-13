import SwiftUI

/// Browse lists opened from Search ("All albums", "All artists", "Songs", "Genres"). Each one
/// shows its saved copy first, refreshes behind it, retries silently in the background
/// when a read fails, and says plainly when it genuinely has nothing.
struct CatalogListScreen: View {
    @EnvironmentObject private var music: Music
    @StateObject private var catalog: Catalog

    init(page: String) {
        _catalog = StateObject(wrappedValue: Catalog(page: page))
    }

    var body: some View {
        let warmIDs = previewWarmIDs(catalog.rows)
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
        .task(id: warmIDs.joined(separator: ",")) { await music.preparePreview(warmIDs) }
        .navigationTitle(catalog.title)
        .catalogLifecycle(catalog)
        .overlay { CatalogPlaceholder(catalog: catalog) }
    }
}

struct CatalogRows: View {
    @EnvironmentObject private var music: Music
    @ObservedObject var catalog: Catalog

    var body: some View {
        let rows = catalog.rows
        let groups = CatalogSection.make(catalog.sections, rowCount: rows.count)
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
        return AnyView(SongRow(song: item, context: SongMenu.Context(page: catalog.page)) {
            music.playRows(catalog.rows, sections: ranges, at: entry.index, context: catalog.playContext)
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
        // Failures retry silently in the background: no banner, no button.
        // Saved rows (or the neutral offline placeholder) stay on screen.
        EmptyView()
    }
}

struct CatalogPlaceholder: View {
    @ObservedObject var catalog: Catalog
    var hasContent = false

    var body: some View {
        if catalog.rows.isEmpty {
            if catalog.error != nil, !hasContent {
                ContentUnavailableView {
                    Label("You're offline", systemImage: "icloud.slash")
                        .accessibilityIdentifier("catalog-offline")
                } description: {
                    Text("Saved music will appear here when the connection returns.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(uiColor: .systemBackground))
            } else if !hasContent {
                // Each screen says in its own words what an empty page means.
                if catalog.loading || !catalog.loaded { ProgressView() }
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
