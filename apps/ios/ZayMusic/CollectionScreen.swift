import SwiftUI

struct CollectionScreen: View {
    @StateObject private var catalog: Catalog
    @AppStorage private var sort: CollectionSongSort
    @State private var query = ""
    @State private var editMode = EditMode.inactive
    @State private var worker = CollectionSongWorker()
    @State private var prepared: OrderedSongs?

    init(collection: CollectionRef? = nil) {
        _catalog = StateObject(wrappedValue: collection.map { Catalog(collection: $0) } ?? Catalog(page: "Liked Songs"))
        let key = collection.map { "\($0.kind).\($0.id)" } ?? "liked"
        _sort = AppStorage(wrappedValue: collection == nil ? .recentlyAdded : .custom, "collectionSort.\(key)")
    }

    private var sortOptions: [CollectionSongSort] {
        switch catalog.collectionKind {
        case "liked": return CollectionSongSort.allCases.filter { $0 != .custom }
        case "playlists": return CollectionSongSort.allCases
        default: return []
        }
    }

    private var order: CollectionOrder {
        CollectionOrder(revision: catalog.rowsRevision,
                        sort: editMode.isEditing || sortOptions.isEmpty ? .custom : sort,
                        query: editMode.isEditing ? "" : query, liked: catalog.collectionKind == "liked")
    }

    var body: some View {
        let rows = catalog.kind == "songs" ? catalog.rows : []
        // SwiftUI moves require the new order in the same update as the drag.
        let background = !editMode.isEditing && rows.count >= 150 ? order : nil
        let current = prepared?.order.revision == catalog.rowsRevision ? prepared : nil
        let list = background == nil ? order.prepare(rows) : current
        CollectionPageList(catalog: catalog, list: list, editingOrder: editMode.isEditing, editOrder: beginEditing)
            .task(id: background) {
                guard let background, prepared?.order != background,
                      let next = await worker.prepare(background, rows: rows),
                      !Task.isCancelled, next.order == order else { return }
                prepared = next
            }
            .modifier(CollectionSearch(query: $query, enabled: !sortOptions.isEmpty && !editMode.isEditing))
            .environment(\.editMode, $editMode)
            .navigationTitle(catalog.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if editMode.isEditing {
                    ToolbarItem(placement: .topBarTrailing) { Button("Done") { editMode = .inactive } }
                } else if catalog.hasCollectionCopy {
                    if !sortOptions.isEmpty {
                        ToolbarItem(placement: .topBarTrailing) {
                            CollectionSortMenu(sort: $sort, options: sortOptions)
                        }
                    }
                }
            }
            .catalogLifecycle(catalog)
    }

    private func beginEditing() {
        query = ""
        editMode = .active
    }
}

private struct CollectionSearch: ViewModifier {
    @Binding var query: String
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Find songs")
        } else {
            content
        }
    }
}

private struct CollectionSortMenu: View {
    @Binding var sort: CollectionSongSort
    let options: [CollectionSongSort]

    var body: some View {
        Menu {
            Picker("Sort by", selection: $sort) {
                ForEach(options) { option in Text(option.label).tag(option) }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down").frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel("Sort")
        .accessibilityValue(sort.label)
        .accessibilityIdentifier("collection-sort")
    }
}

private struct CollectionPageList: View {
    @Environment(Music.self) private var music
    @ObservedObject var catalog: Catalog
    let list: OrderedSongs?
    let editingOrder: Bool
    let editOrder: () -> Void

    var body: some View {
        if !catalog.hasCollectionCopy && catalog.error != nil {
            CatalogPlaceholder(catalog: catalog)
        } else {
            let warmIDs = list?.warmIDs ?? []
            List {
                if !editingOrder {
                    if catalog.collectionKind == "artists" {
                        ArtistHero(catalog: catalog, editOrder: editOrder)
                    } else {
                        CollectionHero(catalog: catalog, songs: list?.songs ?? [], editOrder: editOrder)
                    }
                }
                CatalogStatusRows(catalog: catalog, hasContent: catalog.hasCollectionCopy)
                contentRows
            }
            .listStyle(.plain)
            .task(id: warmIDs) {
                await music.preparePreview(warmIDs)
            }
        }
    }

    @ViewBuilder private var contentRows: some View {
        if !catalog.hasCollectionCopy || list == nil {
            ProgressView().frame(maxWidth: .infinity, minHeight: 56)
                .listRowSeparator(.hidden)
                .accessibilityLabel("Loading songs")
        } else if catalog.collectionKind == "artists" {
            ArtistCollectionSections(catalog: catalog)
        } else if let list, !list.entries.isEmpty {
            CollectionTrackRows(catalog: catalog, entries: list.entries, songs: list.songs, editingOrder: editingOrder)
        } else {
            CollectionEmptyRows(kind: catalog.collectionKind, noMatches: !catalog.rows.isEmpty)
        }
    }
}

private struct CollectionEmptyRows: View {
    @EnvironmentObject private var router: Router
    let kind: String
    var noMatches = false

    private var title: String {
        if noMatches { return "No matching songs" }
        if kind == "liked" { return "Songs you like appear here" }
        if kind == "artists" { return "No releases or songs yet" }
        return "No songs yet"
    }

    var body: some View {
        VStack(spacing: 4) {
            Text(title).font(.headline).multilineTextAlignment(.center)
            if kind == "playlists" && !noMatches {
                Button {
                    router.searchPath.removeAll()
                    router.select(.search)
                } label: {
                    Text("Find songs").frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .listRowSeparator(.hidden)
    }
}

private struct CollectionTrackRows: View {
    @Environment(Music.self) private var music
    @ObservedObject var catalog: Catalog
    let entries: [CatalogRow]
    let songs: [[String: Any]]
    var editingOrder = false
    @State private var pendingRemoval: [String: Any]?

    var body: some View {
        let editing = editingOrder && catalog.ownsPlaylist && !catalog.offline
        ForEach(entries) { entry in
            row(entry, songs: songs)
                .moveDisabled(!editing || catalog.savingPlaylist)
                .deleteDisabled(!editing || catalog.savingPlaylist)
        }
        .onMove(perform: editing ? move : nil)
        .onDelete(perform: editing ? remove : nil)
        .confirmationDialog("Remove this song from its last label?",
                            isPresented: Binding(get: { pendingRemoval != nil },
                                                 set: { if !$0 { pendingRemoval = nil } }),
                            presenting: pendingRemoval) { song in
            Button("Remove label", role: .destructive) { catalog.removePlaylistTrack(song) }
            Button("Keep label", role: .cancel) {}
        } message: { _ in
            Text("Without another label or a saved album, this song will leave your library.")
        }
    }

    private func requestRemoval(_ song: [String: Any]) {
        if let id = catalog.collection?.id, music.librarySync.hasOtherHome(song, excluding: id) {
            catalog.removePlaylistTrack(song)
        } else {
            pendingRemoval = song
        }
    }

    private func row(_ entry: CatalogRow, songs: [[String: Any]]) -> AnyView {
        let album = ["albums", "newAlbums"].contains(catalog.collectionKind)
        let removal = catalog.ownsPlaylist && !catalog.offline && !editingOrder
            ? SongRow.TrailingAction(title: "Remove from this label") { requestRemoval(entry.value) } : nil
        return AnyView(SongRow(song: entry.value, context: SongMenu.Context(page: catalog.page, collection: catalog.collection),
                               trackNumber: album ? (entry.value["track"] as? Int).flatMap { $0 > 0 ? $0 : nil } ?? entry.index + 1 : nil, trailingAction: removal) {
            guard !editingOrder else { return }
            music.playRows(songs, sections: [], at: entry.index, context: catalog.playContext)
        })
    }

    private func move(_ offsets: IndexSet, _ destination: Int) {
        guard offsets.count == 1, let from = offsets.first else { return }
        catalog.movePlaylistTrack(from: from, destination: destination)
    }

    private func remove(_ offsets: IndexSet) {
        // Each stock delete control belongs to one playlist occurrence.
        guard offsets.count == 1, let index = offsets.first, entries.indices.contains(index) else { return }
        requestRemoval(entries[index].value)
    }
}

private struct ArtistCollectionSections: View {
    @ObservedObject var catalog: Catalog
    @State private var showMoreSongs = false

    private var releasesPending: Bool { catalog.extra["artistReleasesPending"] as? Bool == true }
    private var releasesFailed: Bool { catalog.extra["artistReleasesFailed"] as? Bool == true }
    private var hasReleases: Bool { !catalog.artistAlbums.isEmpty || !catalog.artistSingles.isEmpty }

    var body: some View {
        if !catalog.rows.isEmpty {
            Section {
                let songs = showMoreSongs ? catalog.rows : Array(catalog.rows.prefix(5))
                CollectionTrackRows(catalog: catalog, entries: CatalogRow.entries(songs, kind: "songs"),
                                    songs: catalog.rows)
                if catalog.rows.count > 5 {
                    Button { showMoreSongs.toggle() } label: {
                        Text(showMoreSongs ? "See less" : "See more")
                            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(showMoreSongs ? "See fewer popular songs" : "See more popular songs")
                    .listRowSeparator(.hidden)
                }
            } header: {
                Text("Popular").font(.title2.bold()).foregroundStyle(.primary).textCase(nil)
                    .accessibilityAddTraits(.isHeader)
            }
        }
        ArtistReleaseShelfSection(catalog: catalog, shelf: .albums)
        ArtistReleaseShelfSection(catalog: catalog, shelf: .singles)
        ArtistReleasesStatusRow(catalog: catalog)
        if catalog.loaded && !catalog.loading && !releasesPending && !releasesFailed
            && catalog.rows.isEmpty && !hasReleases {
            CollectionEmptyRows(kind: "artists")
        }
    }
}
