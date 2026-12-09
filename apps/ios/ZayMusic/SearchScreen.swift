import SwiftUI

/// Lane F: the Search tab. A stock search field, one row of chips, recent searches and
/// genre tiles when the field is empty, and mixed results the chips narrow without a new
/// search. Everything the core can answer runs off the main thread through `Catalog`.
struct SearchScreen: View {
    @EnvironmentObject private var music: Music
    @StateObject private var omnibar = Catalog(page: "Omnibar")
    @StateObject private var library = Catalog(page: "Search")
    @StateObject private var youtube = Catalog(page: "New music")
    @StateObject private var genres = Catalog(page: "Genres")
    @State private var query = ""
    @State private var chip: SearchChip = .all
    @State private var recent = RecentSearches()
    /// The query the visible results belong to, so switching chips never waits 250 ms.
    @State private var settled = ""

    private struct Request: Equatable {
        let chip: SearchChip
        let query: String
    }

    private var request: Request { Request(chip: chip, query: query) }
    private var text: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var linked: Bool { isYouTubeLink(text) }
    private var showsChips: Bool { !text.isEmpty && !linked }

    private var source: Catalog {
        if linked { return omnibar }
        switch chip {
        case .library: return library
        case .youtube: return youtube
        case .all, .songs, .albums, .artists: return omnibar
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if showsChips { chips.padding(.vertical, 4) }
            if text.isEmpty { browse } else { results }
        }
        .navigationTitle("Search")
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: "Songs, artists or a YouTube link")
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .onSubmit(of: .search, submit)
        .task { await start() }
        .task(id: request) { [request] in await run(request, immediate: false) }
    }

    private var chips: some View {
        FilterChips(options: SearchChip.allCases.map { (value: $0, title: $0.title) },
                    selection: Binding(get: { chip == .all ? nil : chip },
                                       set: { chip = $0 ?? .all }))
            .accessibilityIdentifier("search-filter")
    }

    private var browse: some View {
        SearchBrowse(terms: recent.terms, genres: genres,
                     repeatSearch: search,
                     delete: deleteRecent,
                     clear: clearRecent)
    }

    private var results: some View {
        SearchResults(catalog: source, chip: linked ? .all : chip, query: text,
                      tapped: recordCurrent, search: search)
            .id("\(text)|\(linked ? "link" : chip.rawValue)")
    }

    private func start() async {
        recent = RecentSearchStore.load()
        connect()
        await genres.load()
    }

    /// Typing waits 250 ms for the next keystroke; submitting or picking a chip does not.
    private func run(_ request: Request, immediate: Bool) async {
        let text = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        connect()
        let target = isYouTubeLink(text) ? omnibar : catalog(for: request.chip)
        if !immediate && text != settled {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        }
        settled = text
        await target.load(page: target.page, query: text)
    }

    private func catalog(for chip: SearchChip) -> Catalog {
        switch chip {
        case .library: return library
        case .youtube: return youtube
        case .all, .songs, .albums, .artists: return omnibar
        }
    }

    private func connect() {
        omnibar.connect(to: music)
        library.connect(to: music)
        youtube.connect(to: music)
        genres.connect(to: music)
    }

    private func submit() {
        guard !text.isEmpty else { return }
        record(text)
        settled = text
        let request = self.request
        Task { await run(request, immediate: true) }
    }

    /// Repeats a recent search or a suggestion: the query changes and searches at once.
    private func search(_ term: String) {
        query = term
        record(term)
        settled = term
        let request = Request(chip: chip, query: term)
        Task { await run(request, immediate: true) }
    }

    private func recordCurrent() { record(text) }

    private func record(_ text: String) {
        let before = recent
        recent.record(text)
        if recent != before { RecentSearchStore.save(recent) }
    }

    private func deleteRecent(_ term: String) {
        recent.remove(term)
        RecentSearchStore.save(recent)
    }

    private func clearRecent() {
        recent.clear()
        RecentSearchStore.save(recent)
    }
}

/// The empty field: what was searched before, then the ways into the whole library.
private struct SearchBrowse: View {
    let terms: [String]
    @ObservedObject var genres: Catalog
    let repeatSearch: (String) -> Void
    let delete: (String) -> Void
    let clear: () -> Void

    var body: some View {
        List {
            if !terms.isEmpty {
                Section("Recent searches") {
                    ForEach(terms, id: \.self) { term in
                        Button { repeatSearch(term) } label: {
                            Label(term, systemImage: "clock")
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Searches for this again")
                        .accessibilityIdentifier("recent-\(term)")
                        .swipeActions {
                            Button("Delete", role: .destructive) { delete(term) }
                        }
                    }
                    Button("Clear recent searches", role: .destructive, action: clear)
                        .accessibilityIdentifier("clear-recent-searches")
                }
            }
            Section("Browse") {
                NavigationLink(value: Route.page("All Albums")) {
                    Label("All albums", systemImage: "square.stack")
                }
                NavigationLink(value: Route.page("All Artists")) {
                    Label("All artists", systemImage: "person.2")
                }
                NavigationLink(value: Route.page("Songs")) {
                    Label("Songs", systemImage: "music.note.list")
                }
            }
            if !genres.rows.isEmpty {
                Section("Genres") {
                    GenreGrid(rows: genres.rows)
                }
            }
        }
        .listStyle(.plain)
        .scrollDismissesKeyboard(.immediately)
        .refreshable { await genres.refresh() }
    }
}

/// Two columns of genre tiles, each a muted placeholder gradient from the theme.
private struct GenreGrid: View {
    let rows: [[String: Any]]

    private let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

    var body: some View {
        LazyVGrid(columns: columns, spacing: 12) {
            ForEach(CatalogRow.entries(rows, kind: "genres")) { entry in
                GenreTile(row: entry.value)
            }
        }
        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
        .listRowSeparator(.hidden)
    }
}

private struct GenreTile: View {
    @EnvironmentObject private var router: Router
    let row: [String: Any]

    private var colors: (Color, Color) { Theme.placeholder(for: rowTitle(row)) }

    var body: some View {
        Button { router.openCollection("genres", row: row) } label: {
            ZStack(alignment: .bottomLeading) {
                LinearGradient(colors: [colors.0, colors.1], startPoint: .topLeading, endPoint: .bottomTrailing)
                Text(rowTitle(row))
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .padding(12)
            }
            .frame(minHeight: 76)
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(rowTitle(row)) genre")
        .accessibilityIdentifier("genre-\(rowTitle(row))")
    }
}

/// The results for one query. A resolved playlist or album link gets a header and stock
/// selection instead of the chip's filtering, because it is one collection, not a search.
private struct SearchResults: View {
    @EnvironmentObject private var music: Music
    @EnvironmentObject private var presenter: Presenter
    @ObservedObject var catalog: Catalog
    let chip: SearchChip
    let query: String
    let tapped: () -> Void
    let search: (String) -> Void

    @State private var selecting = false
    @State private var selectedIDs: Set<String> = []

    private var resolvedKind: String {
        let kind = catalog.extra["kind"] as? String ?? ""
        return ["playlist", "album"].contains(kind) ? kind : ""
    }
    private var resolved: Bool { !resolvedKind.isEmpty }
    private var tracks: [[String: Any]] { playableRows(catalog.rows) }
    private var shown: (rows: [[String: Any]], sections: [[String: Any]]) {
        chip.narrowsResults ? filterSearch(catalog.rows, sections: catalog.sections, filter: chip.rawValue)
                            : (catalog.rows, catalog.sections)
    }
    private var selected: [[String: Any]] {
        tracks.filter { selectedIDs.contains($0["id"] as? String ?? "") }
    }
    private var selection: Binding<Set<String>>? { selecting ? $selectedIDs : nil }

    var body: some View {
        VStack(spacing: 0) {
            if resolved {
                ResolvedLinkHeader(kind: resolvedKind,
                                   title: catalog.extra["title"] as? String ?? "",
                                   total: tracks.count,
                                   selectedCount: selectedIDs.count,
                                   selecting: selecting,
                                   start: startSelecting,
                                   finish: finishSelecting,
                                   allSelected: selectedIDs.count == tracks.count && !tracks.isEmpty,
                                   selectAll: toggleAll,
                                   addAll: addAllToPlaylist)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
            }
            List(selection: selection) {
                SearchSuggestions(catalog: catalog, search: search)
                CatalogStatusRows(catalog: catalog)
                if selecting {
                    ForEach(CatalogRow.entries(tracks, kind: "songs")) { entry in
                        SelectableTrackRow(song: entry.value)
                            .tag(entry.id.item)
                    }
                } else {
                    SearchRows(catalog: catalog, rows: shown.rows, sections: shown.sections,
                               tapped: tapped)
                }
            }
            .listStyle(.plain)
            .scrollDismissesKeyboard(.immediately)
            .refreshable { await catalog.refresh() }
            .environment(\.editMode, .constant(selecting ? .active : .inactive))
            .overlay { placeholder }
            .safeAreaInset(edge: .bottom) {
                if selecting {
                    SelectionBar(count: selectedIDs.count,
                                 addToPlaylist: { addSelectionToPlaylist() },
                                 addToServer: { addSelectionToServer() })
                }
            }
        }
    }

    @ViewBuilder private var placeholder: some View {
        if selecting {
            EmptyView()
        } else if catalog.loading || !catalog.loaded || catalog.error != nil {
            CatalogPlaceholder(catalog: catalog, showsEmpty: false)
        } else if shown.rows.isEmpty {
            if catalog.offline {
                ContentUnavailableView("You're offline", systemImage: "icloud.slash",
                                       description: Text("Search needs a connection to your server."))
            } else if resolved {
                ContentUnavailableView("No tracks in this link", systemImage: "link",
                                       description: Text("Try another YouTube link."))
            } else {
                SearchEmptyState(query: query, chip: chip,
                                 filtered: chip.narrowsResults && !catalog.rows.isEmpty)
            }
        }
    }

    private func startSelecting() {
        selecting = true
        selectedIDs = []
    }

    private func finishSelecting() {
        selecting = false
        selectedIDs = []
    }

    private func toggleAll() {
        selectedIDs = selectedIDs.count == tracks.count ? [] : Set(tracks.compactMap { $0["id"] as? String })
    }

    private func addAllToPlaylist() {
        presenter.present(.playlist(PlaylistSelection(songs: tracks)), from: .tab)
    }

    private func addSelectionToPlaylist() {
        guard !selected.isEmpty else { return }
        presenter.present(.playlist(PlaylistSelection(songs: selected)), from: .tab)
    }

    private func addSelectionToServer() {
        guard !selected.isEmpty else { return }
        music.addPreviewsToServer(selected)
        finishSelecting()
    }
}

/// "Did you mean", and suggestion chips when the query found nothing.
private struct SearchSuggestions: View {
    @ObservedObject var catalog: Catalog
    let search: (String) -> Void

    var body: some View {
        let correction = searchCorrection(catalog.extra["correction"])
        if !correction.isEmpty && correction.caseInsensitiveCompare(catalog.query) != .orderedSame {
            Button { search(correction) } label: {
                (Text("Did you mean ").foregroundStyle(.secondary) + Text(correction).foregroundStyle(Theme.accent)
                    + Text("?").foregroundStyle(.secondary))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .listRowSeparator(.hidden)
            .accessibilityIdentifier("search-correction")
        }
        let values = (catalog.extra["suggestions"] as? [String] ?? []).filter { !$0.isEmpty }
        let suggestions = values.enumerated().filter { values.firstIndex(of: $0.element) == $0.offset }.map(\.element)
        if catalog.rows.isEmpty && !catalog.loading && !catalog.query.isEmpty && !suggestions.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(suggestions, id: \.self) { suggestion in
                        Button(suggestion) { search(suggestion) }.buttonStyle(.bordered)
                    }
                }
                .padding(.vertical, 2)
            }
            .listRowSeparator(.hidden)
        }
    }
}

/// The header of a resolved YouTube playlist or album, with its two actions.
private struct ResolvedLinkHeader: View {
    let kind: String
    let title: String
    let total: Int
    let selectedCount: Int
    let selecting: Bool
    let start: () -> Void
    let finish: () -> Void
    let allSelected: Bool
    let selectAll: () -> Void
    let addAll: () -> Void

    private var heading: String {
        if !title.isEmpty { return title }
        return kind == "album" ? "YouTube album" : "YouTube playlist"
    }
    private var detail: String {
        if selecting { return "\(selectedCount) of \(total) selected" }
        return "\(total) track\(total == 1 ? "" : "s") from YouTube"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(heading).font(.headline)
            Text(detail).font(.subheadline).foregroundStyle(.secondary)
            if total > 0 {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { buttons }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 8) { buttons }
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .font(.subheadline)
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        if selecting {
            Button(allSelected ? "Select none" : "Select all", action: selectAll)
                .accessibilityIdentifier("resolved-select-all")
            Button("Done", action: finish)
                .accessibilityIdentifier("resolved-select-done")
        } else {
            Button(action: addAll) { Label("Add all to playlist", systemImage: "text.badge.plus") }
                .accessibilityIdentifier("resolved-add-all")
            Button("Select", action: start)
                .accessibilityIdentifier("resolved-select")
        }
    }
}

/// The list of results: sections keep the core's ranking, and each row keeps its own tap.
private struct SearchRows: View {
    @EnvironmentObject private var music: Music
    @ObservedObject var catalog: Catalog
    let rows: [[String: Any]]
    let sections: [[String: Any]]
    let tapped: () -> Void

    private var groups: [CatalogSection] { CatalogSection.make(sections, rowCount: rows.count) }
    private var ranges: [Range<Int>] { groups.map(\.range) }

    var body: some View {
        ForEach(groups) { section in
            Section {
                ForEach(CatalogRow.entries(Array(rows[section.range]), kind: catalog.kind,
                                           startingAt: section.range.lowerBound)) { entry in
                    SearchResultRow(entry: entry, catalog: catalog, rows: rows, ranges: ranges, tapped: tapped)
                }
            } header: {
                if !section.title.isEmpty {
                    Text(section.title).font(.title3.bold()).foregroundStyle(.primary).textCase(nil)
                }
            }
        }
    }
}

private struct SearchResultRow: View {
    @EnvironmentObject private var music: Music
    let entry: CatalogRow
    let catalog: Catalog
    let rows: [[String: Any]]
    let ranges: [Range<Int>]
    let tapped: () -> Void

    var body: some View {
        if entry.id.kind == "songs" {
            SongRow(song: entry.value) {
                tapped()
                music.playRows(rows, sections: ranges, at: entry.index, context: catalog.playContext)
            }
        } else {
            CollectionRow(item: entry.value, kind: entry.id.kind, page: "Search")
                .simultaneousGesture(TapGesture().onEnded { tapped() })
        }
    }
}

/// A track in the resolved link's stock edit mode: no button, so the row selects.
private struct SelectableTrackRow: View {
    let song: [String: Any]

    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(item: song, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(rowTitle(song)).lineLimit(1)
                Text(rowSubtitle(song, kind: "songs"))
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if let duration = song["duration"] as? Double, duration > 0 {
                Text(clockText(duration)).font(.footnote).monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .accessibilityIdentifier("select-\(song["id"] as? String ?? "unknown")")
    }
}

/// The bottom bar while selecting: what will happen, and to how many tracks.
private struct SelectionBar: View {
    let count: Int
    let addToPlaylist: () -> Void
    let addToServer: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            Text(count == 1 ? "1 song selected" : "\(count) songs selected")
                .font(.footnote).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button(action: addToPlaylist) {
                    Label("Add to playlist", systemImage: "text.badge.plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .accessibilityLabel("Add to playlist")
                .accessibilityValue(count == 1 ? "1 song" : "\(count) songs")
                .accessibilityIdentifier("selection-add-playlist")

                Button(action: addToServer) {
                    Label("Add to server", systemImage: "icloud.and.arrow.up")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .accessibilityLabel("Add to server")
                .accessibilityValue(count == 1 ? "1 song" : "\(count) songs")
                .accessibilityIdentifier("selection-add-server")
            }
            .disabled(count == 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

private struct SearchEmptyState: View {
    let query: String
    let chip: SearchChip
    let filtered: Bool

    var body: some View {
        if filtered {
            ContentUnavailableView("No \(chip.title.lowercased()) for “\(query)”",
                                   systemImage: "line.3.horizontal.decrease.circle",
                                   description: Text("Try another filter."))
        } else {
            ContentUnavailableView.search(text: query)
        }
    }
}

extension Music {
    /// Sends the chosen YouTube tracks to the server one by one, with one toast for the batch.
    func addPreviewsToServer(_ songs: [[String: Any]]) {
        let previews = songs.filter { ($0["id"] as? String)?.hasPrefix("yt:") == true }
        guard !previews.isEmpty else {
            toasts.show("These songs are already on your server", style: .info)
            return
        }
        guard let core else {
            toasts.show("Cannot open local catalog.", style: .error)
            return
        }
        let count = previews.count
        let payload = previews.map { encodeJSON($0) }
        toasts.show("Adding \(count) song\(count == 1 ? "" : "s") to your server", style: .info)
        Task {
            var failed = 0
            for json in payload {
                do { _ = try await Task.detached { try core.acquireSong(songJson: json) }.value }
                catch { failed += 1 }
            }
            changes.send(.management)
            Task { await checkServerAttention() }
            if failed > 0 {
                toasts.show("\(failed) song\(failed == 1 ? "" : "s") could not be added. Try again.", style: .error)
            }
        }
    }
}
