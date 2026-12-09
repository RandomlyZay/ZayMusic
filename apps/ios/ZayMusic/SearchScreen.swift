import SwiftUI

struct SearchScreen: View {
    @EnvironmentObject private var music: Music
    @StateObject private var catalog = Catalog(page: "Omnibar")
    @FocusState private var searchFocused: Bool
    @State private var query = ""
    @State private var mode = "Omnibar"
    @State private var filter = "all"
    @State private var selecting = false
    @State private var selectedIDs: Set<String> = []

    private struct Request: Equatable {
        let mode: String
        let query: String
    }

    private static let filters = [("all", "All"), ("songs", "Songs"), ("albums", "Albums"), ("library", "Library")]
    private var request: Request { Request(mode: mode, query: query) }
    private var shown: (rows: [[String: Any]], sections: [[String: Any]]) {
        filterSearch(catalog.rows, sections: catalog.sections, filter: filter)
    }
    private var resolvedKind: String {
        let kind = catalog.extra["kind"] as? String ?? ""
        return ["playlist", "album"].contains(kind) ? kind : ""
    }

    var body: some View {
        VStack(spacing: 12) {
            searchField
            Picker("Show", selection: $filter) {
                ForEach(Self.filters, id: \.0) { Text($0.1).tag($0.0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .accessibilityIdentifier("search-filter")
            SearchSuggestions(catalog: catalog, search: search)
            results
        }
        .navigationTitle("Search")
        .toolbar { ToolbarItem(placement: .topBarLeading) { searchSource } }
        .task(id: request) { [request] in
            catalog.connect(to: music)
            if catalog.loaded || catalog.loading {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
            await catalog.load(page: request.mode, query: request.query)
        }
        .onChange(of: request) { _, _ in selecting = false; selectedIDs = [] }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search or paste a YouTube URL", text: $query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($searchFocused)
                .onSubmit { searchFocused = false; search(query) }
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
            }
        }
        .padding(10)
        .background(Theme.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(.horizontal)
    }

    private var searchSource: some View {
        Menu {
            Picker("Search in", selection: $mode) {
                Label("Library and YouTube", systemImage: "globe").tag("Omnibar")
                Label("Library only", systemImage: "books.vertical").tag("Search")
                Label("New music only", systemImage: "sparkles").tag("New music")
            }
        } label: {
            Image(systemName: "line.3.horizontal.decrease.circle").foregroundStyle(.primary)
        }
        .accessibilityLabel("Search source")
        .accessibilityIdentifier("search-source")
    }

    private var results: some View {
        let shown = shown
        return List {
            if !resolvedKind.isEmpty {
                ResolvedLinkHeader(kind: resolvedKind, title: catalog.extra["title"] as? String ?? "", tracks: catalog.playable,
                                   selecting: $selecting, selectedIDs: $selectedIDs)
            }
            CatalogStatusRows(catalog: catalog)
            CatalogRows(catalog: catalog, filteredRows: shown.rows, filteredSections: shown.sections,
                        selectedIDs: selecting ? selectedIDs : nil, toggleSelection: selecting ? toggle : nil)
        }
        .listStyle(.plain)
        .refreshable { await catalog.refresh() }
        .overlay {
            if catalog.loading || !catalog.loaded || catalog.error != nil {
                CatalogPlaceholder(catalog: catalog, showsEmpty: false)
            } else if shown.rows.isEmpty && !catalog.offline && resolvedKind.isEmpty {
                SearchEmptyState(query: catalog.query, filter: Self.filters.first { $0.0 == filter }?.1.lowercased() ?? "results",
                                 filtered: filter != "all" && !catalog.rows.isEmpty)
            }
        }
    }

    private func search(_ text: String) {
        query = text
        let request = Request(mode: mode, query: text)
        Task {
            catalog.connect(to: music)
            await catalog.load(page: request.mode, query: request.query)
        }
    }

    private func toggle(_ id: String) {
        if selectedIDs.contains(id) { selectedIDs.remove(id) } else { selectedIDs.insert(id) }
    }
}

private struct SearchSuggestions: View {
    @ObservedObject var catalog: Catalog
    let search: (String) -> Void

    var body: some View {
        let correction = searchCorrection(catalog.extra["correction"])
        let values = (catalog.extra["suggestions"] as? [String] ?? []).filter { !$0.isEmpty }
        let suggestions = values.enumerated().filter { values.firstIndex(of: $0.element) == $0.offset }.map(\.element)
        if !correction.isEmpty && correction.caseInsensitiveCompare(catalog.query) != .orderedSame {
            Button { search(correction) } label: {
                (Text("Did you mean ").foregroundStyle(.secondary) + Text(correction).bold().foregroundStyle(Theme.accent) + Text("?").foregroundStyle(.secondary))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .padding(.horizontal)
            .accessibilityIdentifier("search-correction")
        }
        if catalog.rows.isEmpty && !catalog.loading && !catalog.query.isEmpty && !suggestions.isEmpty {
            ScrollView(.horizontal) {
                HStack {
                    ForEach(suggestions, id: \.self) { suggestion in
                        Button(suggestion) { search(suggestion) }.buttonStyle(.bordered)
                    }
                }
                .padding(.horizontal)
            }
            .scrollIndicators(.hidden)
        }
    }
}

private struct ResolvedLinkHeader: View {
    @EnvironmentObject private var presenter: Presenter
    let kind: String
    let title: String
    let tracks: [[String: Any]]
    @Binding var selecting: Bool
    @Binding var selectedIDs: Set<String>

    private var trackIDs: Set<String> { Set(tracks.compactMap { $0["id"] as? String }) }
    private var selected: [[String: Any]] { tracks.filter { selectedIDs.contains($0["id"] as? String ?? "") } }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.isEmpty ? (kind == "album" ? "YouTube album" : "YouTube playlist") : title).font(.headline)
            Text("\(tracks.count) track\(tracks.count == 1 ? "" : "s") from YouTube").font(.subheadline).foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { buttons }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 8) { buttons }
            }
            .buttonStyle(.bordered)
            .font(.subheadline)
            .disabled(tracks.isEmpty)
        }
        .listRowSeparator(.hidden)
    }

    @ViewBuilder private var buttons: some View {
        if selecting {
            Button(selectedIDs == trackIDs ? "Select none" : "Select all") {
                selectedIDs = selectedIDs == trackIDs ? [] : trackIDs
            }
            Button("Add \(selected.count) to playlist") {
                presenter.present(.playlist(PlaylistSelection(songs: selected)), from: .tab)
            }
            .disabled(selected.isEmpty)
            .accessibilityIdentifier("resolved-add-selected")
            Button("Done") { selecting = false; selectedIDs = [] }
        } else {
            Button { selecting = true; selectedIDs = trackIDs } label: { Label("Select songs", systemImage: "checkmark.circle") }
                .accessibilityIdentifier("resolved-select")
            Button { presenter.present(.playlist(PlaylistSelection(songs: tracks)), from: .tab) } label: {
                Label("Add all to playlist", systemImage: "text.badge.plus")
            }
        }
    }
}

private struct SearchEmptyState: View {
    let query: String
    let filter: String
    let filtered: Bool

    var body: some View {
        if query.isEmpty {
            ContentUnavailableView("Search your music", systemImage: "magnifyingglass",
                                   description: Text("Find songs, albums and artists, or paste a YouTube link."))
        } else if filtered {
            ContentUnavailableView("No \(filter) for “\(query)”", systemImage: "line.3.horizontal.decrease.circle",
                                   description: Text("Try another filter."))
        } else {
            ContentUnavailableView.search(text: query)
        }
    }
}
