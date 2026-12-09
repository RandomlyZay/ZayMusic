import SwiftUI

/// Your Library: one list of what you saved, filtered and sorted by the row above it, as in Spotify.
struct LibraryScreen: View {
    @EnvironmentObject private var music: Music
    @EnvironmentObject private var router: Router
    @StateObject private var catalog = Catalog(page: "Library")
    @State private var filter: String?
    @State private var sort = "recent"
    @State private var text = ""
    @State private var namingPlaylist = false
    @State private var playlistName = ""
    @State private var creating = false

    static let filters: [(id: String, title: String)] = [("playlists", "Playlists"), ("albums", "Albums"), ("artists", "Artists")]
    static let sorts: [(id: String, title: String)] = [("recent", "Recently played"), ("added", "Recently added"), ("name", "Alphabetical")]
    /// One core page holds everything; the chips, sort and search narrow it on the phone, so no tap blanks the list.
    static let query = encodeJSON(["filter": "all", "sort": "recent", "text": ""], sorted: true)

    var body: some View {
        let visible = libraryRows(catalog.rows, filter: filter, sort: sort, text: text)
        let collections = visible.filter { $0["browseKind"] as? String != "liked" }
        List {
            Section {
                LibraryControls(filter: $filter, sort: $sort) { router.open(.page("Downloads")) }
            }
            Section {
                CatalogStatusRows(catalog: catalog, hasContent: !catalog.rows.isEmpty)
                if catalog.rows.isEmpty && (catalog.loading || !catalog.loaded) {
                    ProgressView().frame(maxWidth: .infinity).listRowSeparator(.hidden)
                }
                if let liked = visible.first(where: { $0["browseKind"] as? String == "liked" }) { LibraryCollectionRow(item: liked, kind: "liked") }
                if showsDownloadsRow { LibraryDownloadsRow() }
                ForEach(CatalogRow.entries(collections, kind: "library")) { entry in
                    LibraryCollectionRow(item: entry.value, kind: entry.id.kind)
                }
                if showsEmpty(visible, collections) {
                    LibraryEmptyRow(state: libraryEmptyState(filter: filter, text: text)) { action in
                        switch action {
                        case .newPlaylist: startPlaylist()
                        case .search: router.select(.search)
                        case .none: break
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .searchable(text: $text, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search Your Library")
        .navigationTitle("Your Library")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { startPlaylist() } label: {
                    Image(systemName: "plus").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("New playlist")
                .accessibilityIdentifier("library-new-playlist")
            }
        }
        .task {
            catalog.connect(to: music)
            await catalog.load(page: "Library", query: Self.query)
        }
        .refreshable { await catalog.refresh() }
        .alert("New playlist", isPresented: $namingPlaylist) {
            TextField("Playlist name", text: $playlistName)
            Button("Cancel", role: .cancel) { playlistName = "" }
            Button("Create") { createPlaylist() }
                .disabled(playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            Text("Name your playlist.")
        }
        .overlay {
            if catalog.rows.isEmpty, catalog.error != nil {
                CatalogPlaceholder(catalog: catalog, showsEmpty: false)
            }
        }
    }

    /// The unfiltered list shows Downloads; the Downloaded chip opens that page directly.
    private var showsDownloadsRow: Bool {
        filter == nil && text.isEmpty
    }

    private func showsEmpty(_ visible: [[String: Any]], _ collections: [[String: Any]]) -> Bool {
        guard catalog.loaded, !catalog.loading, catalog.error == nil, collections.isEmpty else { return false }
        // A search that only matched the pinned Liked Songs row is not an empty list.
        if searching { return visible.isEmpty }
        return true
    }

    private var searching: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func startPlaylist() {
        playlistName = ""
        namingPlaylist = true
    }

    private func createPlaylist() {
        let name = playlistName.trimmingCharacters(in: .whitespacesAndNewlines)
        playlistName = ""
        guard !name.isEmpty, !creating else { return }
        creating = true
        Task {
            let result = await music.mutatePlaylist(["op": "create", "name": name])
            creating = false
            guard let id = createdPlaylistID(result),
                  let reference = CollectionRef(kind: "playlists", row: ["id": id, "name": name]) else { return }
            router.open(.collection(reference))
        }
    }
}

/// Filter chips plus the quiet sort row, as one block under the title.
private struct LibraryControls: View {
    @Binding var filter: String?
    @Binding var sort: String
    let openDownloads: () -> Void

    private var sortTitle: String { LibraryScreen.sorts.first { $0.id == sort }?.title ?? "Sort" }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            LibraryChips(filter: $filter, openDownloads: openDownloads)
            Menu {
                Picker("Sort by", selection: $sort) {
                    ForEach(LibraryScreen.sorts, id: \.id) { Text($0.title).tag($0.id) }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.up.arrow.down")
                    Text(sortTitle)
                    Spacer(minLength: 0)
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Sort Your Library")
            .accessibilityValue(sortTitle)
            .accessibilityIdentifier("library-sort")
            .padding(.horizontal, 16)
        }
        .padding(.top, 4)
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
    }
}

/// Playlists, Albums, Artists narrow the list; Downloaded opens the offline songs.
private struct LibraryChips: View {
    @Binding var filter: String?
    let openDownloads: () -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(LibraryScreen.filters, id: \.id) { option in
                    FilterChip(title: option.title, selected: filter == option.id) {
                        filter = filter == option.id ? nil : option.id
                    }
                }
                FilterChip(title: "Downloaded", selected: false, action: openDownloads)
                    .accessibilityHint("Opens your downloads")
            }
            .padding(.horizontal, 16)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
    }
}

/// A saved playlist, album or artist. Play starts it; the swipe removes it from Your Library.
private struct LibraryCollectionRow: View {
    @EnvironmentObject private var music: Music
    @EnvironmentObject private var presenter: Presenter
    @Environment(\.presentationHost) private var host
    let item: [String: Any]
    let kind: String

    var body: some View {
        CollectionRow(item: item, kind: kind, page: "Library", libraryItem: true)
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                Button { music.playShortcut(item) } label: {
                    Label("Play", systemImage: "play.fill")
                }
                .tint(Theme.accent)
            }
            .swipeActions(edge: .trailing) { removal }
    }

    @ViewBuilder private var removal: some View {
        switch kind {
        case "playlists":
            if let id = item["id"] as? String {
                Button(role: .destructive) { presenter.confirm(.deletePlaylist(id), from: host) } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        case "albums":
            Button { Task { await music.library("unsave", item: item, kind: "albums") } } label: {
                Label("Remove", systemImage: "minus.circle")
            }
        case "artists":
            Button { Task { await music.library("unsave", item: item, kind: "artists") } } label: {
                Label("Unfollow", systemImage: "person.badge.minus")
            }
        default:
            EmptyView()
        }
    }
}

private struct LibraryDownloadsRow: View {
    @EnvironmentObject private var router: Router
    var body: some View {
        Button { router.open(.page("Downloads")) } label: {
            LibraryRow(title: "Downloads", subtitle: "Available offline", symbol: "arrow.down.circle.fill")
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 12))
    }
}

/// The one message under the chips when the chosen filter has nothing in it, with a way forward.
private struct LibraryEmptyRow: View {
    let state: ListEmptyState
    let choose: (ListEmptyState.Action) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !state.title.isEmpty {
                Text(state.title).font(.headline)
            }
            Text(state.message).font(.subheadline).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if state.action != .none {
                Button(state.action == .newPlaylist ? "New playlist" : "Find music") {
                    choose(state.action)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .frame(minHeight: 44)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
        .listRowSeparator(.hidden)
    }
}

/// A row that opens a page rather than a collection: icon tile, title and a short description.
struct LibraryRow: View {
    let title: String
    let subtitle: String
    var kind: ArtKind = .other
    var symbol: String? = nil
    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(item: ["name": title], kind: kind, size: 52, symbol: symbol)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(.primary)
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }
}
