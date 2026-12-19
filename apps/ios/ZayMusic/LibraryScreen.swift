import SwiftUI

/// Library opens on labels. The picker reuses this list, keeping names and artwork in place.
struct LibraryScreen: View {
    @Environment(Music.self) private var music
    @EnvironmentObject private var router: Router
    @StateObject private var catalog = Catalog(page: "Library")
    @State private var filter: String? = "playlists"
    @State private var combining = false
    @State private var selectedLabels: [String] = []
    @State private var sort = "recent"
    @State private var text = ""
    @State private var namingPlaylist = false
    @State private var playlistName = ""
    @State private var creating = false

    static let filters: [(id: String, title: String)] = [("playlists", "Labels"), ("albums", "Albums"), ("artists", "Artists")]
    static let sorts: [(id: String, title: String)] = [("recent", "Recently played"), ("added", "Recently added"), ("name", "Alphabetical")]
    /// One core page holds everything; the chips, sort and search narrow it on the phone, so no tap blanks the list.
    static let query = encodeJSON(["filter": "all", "sort": "recent", "text": ""], sorted: true)

    var body: some View {
        List {
            if !combining {
                LibraryControls(filter: $filter, showMix: labels.count > 1) { combining = true }
            }
            LibrarySection(catalog: catalog, filter: filter, sort: sort, text: text,
                           combining: combining, selectedLabels: $selectedLabels, startPlaylist: startPlaylist)
        }
        .listStyle(.plain)
        .safeAreaInset(edge: .bottom) {
            if combining { ShowMixButton(count: selectedLabels.count, show: openMix) }
        }
        .searchable(text: $text, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search Your Library")
        .navigationTitle(combining ? "Combine labels" : "Your Library")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if combining {
                    Button("Cancel") { resetSelection() }
                } else {
                    Button { startPlaylist() } label: {
                        Image(systemName: "plus").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("New label")
                    .accessibilityIdentifier("library-new-playlist")
                    .disabled(creating)
                    LibraryOptions(sort: $sort,
                                   openDownloads: { router.open(.page("Downloads")) },
                                   reportProblem: { router.showsReport = true })
                }
            }
        }
        .onAppear { router.librarySearchText = text }
        .onChange(of: text) { _, value in router.librarySearchText = value }
        .onChange(of: labels.map(\.id)) { _, ids in
            selectedLabels.removeAll { !ids.contains($0) }
            if ids.count < 2 { resetSelection() }
        }
        .task {
            catalog.connect(to: music)
            await catalog.load(page: "Library", query: Self.query)
        }
        .refreshable { await catalog.refresh() }
        .alert("New label", isPresented: $namingPlaylist) {
            TextField("Label name", text: $playlistName)
            Button("Cancel", role: .cancel) { playlistName = "" }
            Button("Create") { createPlaylist() }
                .disabled(playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .overlay {
            if catalog.rows.isEmpty, catalog.error != nil {
                CatalogPlaceholder(catalog: catalog)
            }
        }
    }

    private var labels: [CollectionRef] {
        catalog.rows.compactMap {
            $0["browseKind"] as? String == "playlists" ? CollectionRef(kind: "playlists", row: $0) : nil
        }
    }

    private func resetSelection() {
        combining = false
        selectedLabels = []
    }

    private func openMix() {
        let available = labels
        let selected = selectedLabels.compactMap { id in available.first { $0.id == id } }
        guard selected.count > 1 else { return }
        router.open(.labelMix(selected))
    }

    private func startPlaylist() {
        playlistName = ""
        namingPlaylist = true
    }

    private func createPlaylist() {
        let name = playlistName.trimmingCharacters(in: .whitespacesAndNewlines)
        playlistName = ""
        guard !name.isEmpty, !creating else { return }
        filter = "playlists"
        text = ""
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

private struct LibrarySection: View {
    @Environment(Music.self) private var music
    @EnvironmentObject private var router: Router
    @ObservedObject var catalog: Catalog
    let filter: String?
    let sort: String
    let text: String
    let combining: Bool
    @Binding var selectedLabels: [String]
    let startPlaylist: () -> Void

    var body: some View {
        let visible = libraryRows(catalog.rows, filter: filter, sort: sort, text: text)
        let collections = visible.filter { $0["browseKind"] as? String != "liked" }
        Section {
            CatalogStatusRows(catalog: catalog, hasContent: !catalog.rows.isEmpty)
            if catalog.rows.isEmpty && (catalog.loading || !catalog.loaded) {
                ProgressView().frame(maxWidth: .infinity).listRowSeparator(.hidden)
            }
            if !combining, filter == "playlists", let liked = visible.first(where: { $0["browseKind"] as? String == "liked" }) {
                LibraryCollectionRow(item: liked, kind: "liked")
            }
            if listenLaterShows {
                ListenLaterLibraryRow()
            }
            ForEach(CatalogRow.entries(collections, kind: "library")) { entry in
                if combining {
                    LabelSelectRow(item: entry.value, selected: selectedLabels.contains(entry.id.item)) {
                        let id = entry.id.item
                        if selectedLabels.contains(id) { selectedLabels.removeAll { $0 == id } }
                        else { selectedLabels.append(id) }
                    }
                } else {
                    LibraryCollectionRow(item: entry.value, kind: entry.id.kind)
                }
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

    private func showsEmpty(_ visible: [[String: Any]], _ collections: [[String: Any]]) -> Bool {
        guard catalog.loaded, !catalog.loading, catalog.error == nil, collections.isEmpty else { return false }
        // A search that only matched a pinned row is not an empty list.
        if searching {
            if combining || filter != "playlists" { return true }
            return visible.isEmpty && !listenLaterShows
        }
        return true
    }

    private var searching: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Listen Later sits under Liked Songs on the Labels filter, outside the
    /// mix picker. Library search finds it by its name or a song saved there;
    /// the labels underneath keep matching as before.
    private var listenLaterShows: Bool {
        guard !combining, filter == "playlists" else { return false }
        let needle = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return true }
        if "listen later".contains(needle) { return true }
        return music.listenLater.songs.contains { song in
            [rowTitle(song), song["artist"] as? String, song["album"] as? String]
                .compactMap { $0 }
                .contains { $0.localizedStandardContains(needle) }
        }
    }
}

private struct LibraryOptions: View {
    @Binding var sort: String
    let openDownloads: () -> Void
    let reportProblem: () -> Void

    var body: some View {
        Menu {
            Picker("Sort by", selection: $sort) {
                ForEach(LibraryScreen.sorts, id: \.id) { Text($0.title).tag($0.id) }
            }
            Button(action: openDownloads) { Label("Downloads", systemImage: "arrow.down.circle") }
            Button(action: reportProblem) { Label("Report a problem", systemImage: "exclamationmark.bubble") }
                .accessibilityIdentifier("report-problem")
        } label: {
            RowMenuLabel()
        }
        .accessibilityLabel("Library options")
        .accessibilityIdentifier("library-sort")
    }
}

private struct LibraryControls: View {
    @Binding var filter: String?
    let showMix: Bool
    let combine: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(LibraryScreen.filters, id: \.id) { option in
                        FilterChip(title: option.title, selected: filter == option.id) {
                            filter = option.id
                        }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            if showMix && filter == "playlists" {
                Button(action: combine) {
                    Label("Mix", systemImage: "square.stack.3d.up")
                        .font(.subheadline.weight(.medium))
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("Combine labels")
                .buttonStyle(.borderless)
            }
        }
        .listRowSeparator(.hidden)
    }
}

private struct ShowMixButton: View {
    let count: Int
    let show: () -> Void

    var body: some View {
        Button(action: show) {
            Text(count < 2 ? "Choose at least two labels" : "Show songs · \(count) labels")
                .font(.headline)
                .foregroundStyle(count < 2 ? Color.secondary : .black)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(count < 2 ? Theme.elevated : Theme.accent, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(count < 2)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
    }
}

private struct LabelSelectRow: View {
    let item: [String: Any]
    let selected: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 12) {
                ArtworkView(item: item, kind: .playlist, size: 52)
                Text(rowTitle(item)).lineLimit(2)
                Spacer()
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title2).foregroundStyle(selected ? Theme.accent : Color.secondary)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .listRowSeparator(.hidden)
    }
}

/// A saved playlist, album or artist. Play starts it; the swipe removes it from Your Library.
private struct LibraryCollectionRow: View {
    @Environment(Music.self) private var music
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
            Button { Task { await music.updateBookmark(item, kind: "albums", saved: true) } } label: {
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
                Button(state.action == .newPlaylist ? "New label" : "Find music") {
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

/// Listen Later pinned under Liked Songs. It is not a label, so it never
/// enters the mix picker; the labels below stay available beside it.
private struct ListenLaterLibraryRow: View {
    @Environment(Music.self) private var music
    @EnvironmentObject private var router: Router

    private var subtitle: String {
        guard music.listenLater.loaded else { return "Songs to hear later" }
        let count = music.listenLater.songs.count
        return count == 0 ? "No songs yet" : listenLaterCountText(count)
    }

    var body: some View {
        Button { router.open(.page("Listen Later")) } label: {
            LibraryRow(title: "Listen Later", subtitle: subtitle, symbol: "clock.fill")
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Listen Later")
        .accessibilityValue(subtitle)
        .accessibilityIdentifier("library-listen-later")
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
