import SwiftUI

struct LibraryScreen: View {
    @EnvironmentObject private var music: Music
    @StateObject private var catalog = Catalog(page: "Library")
    @State private var libraryFilter = "all"
    @State private var librarySort = "recent"
    @State private var libraryText = ""

    static let libraryFilters: [(id: String, title: String)] = [("all", "All"), ("playlists", "Playlists"), ("albums", "Albums"), ("artists", "Artists")]
    static let librarySorts: [(id: String, title: String)] = [("recent", "Recently played"), ("added", "Recently added"), ("name", "Alphabetical")]

    var body: some View {
        List {
            CatalogStatusRows(catalog: catalog)
            // Searching Your Library shows only matching items, like Spotify.
            if libraryText.isEmpty {
                Section {
                    libraryLink("Liked Songs", "Pinned playlist", kind: .liked)
                    libraryLink("Downloads", "Available offline", symbol: "arrow.down.circle.fill")
                    libraryLink("Queue", "What plays next", symbol: "list.number")
                }
                Section("Collections") {
                    libraryLink("Playlists", "Your playlists", kind: .playlist)
                    libraryLink("Albums", "Saved albums", kind: .album)
                    libraryLink("Artists", "Followed artists", kind: .artist)
                }
                Section("Browse") {
                    libraryLink("All Albums", "Every album in the library", symbol: "square.stack.fill")
                    libraryLink("All Artists", "Every artist in the library", symbol: "person.2.fill")
                    libraryLink("Songs", "Every song in the library", kind: .song)
                    libraryLink("Genres", "Browse by genre", kind: .genre)
                    libraryLink("Recently Added", "Newest albums", symbol: "sparkles")
                    libraryLink("Recently Played", "Albums you played lately", symbol: "clock.arrow.circlepath")
                    libraryLink("Recent Songs", "Your listening history on this device", symbol: "clock.fill")
                    libraryLink("Recent Collections", "Albums and playlists you played", symbol: "rectangle.stack.badge.play")
                }
            }
            Section {
                // The pinned Liked Songs link above stands in for the core's pinned row.
                ForEach(CatalogRow.entries(items, kind: "library")) { entry in
                    AnyView(CollectionRow(item: entry.value, kind: entry.id.kind, page: "Library", libraryItem: true))
                }
                if !catalog.loaded && libraryText.isEmpty {
                    ProgressView().frame(maxWidth: .infinity).listRowSeparator(.hidden)
                }
                if catalog.loaded && catalog.error == nil && items.isEmpty && !catalog.loading {
                    Text(libraryText.isEmpty ? "Saved playlists, albums and artists appear here." : "No matches in Your Library")
                        .foregroundStyle(.secondary).listRowSeparator(.hidden)
                }
            } header: {
                HStack {
                    Text(libraryText.isEmpty ? "All in Your Library" : "Results")
                    Spacer()
                    Menu {
                        Picker("Show", selection: $libraryFilter) {
                            ForEach(Self.libraryFilters, id: \.id) { Text($0.title).tag($0.id) }
                        }
                        Picker("Sort by", selection: $librarySort) {
                            ForEach(Self.librarySorts, id: \.id) { Text($0.title).tag($0.id) }
                        }
                    } label: {
                        Label(Self.librarySorts.first { $0.id == librarySort }?.title ?? "Sort", systemImage: "arrow.up.arrow.down")
                            .font(.footnote)
                    }
                    .accessibilityLabel("Filter and sort Your Library")
                    .accessibilityIdentifier("library-sort")
                }
                .textCase(nil)
            }
        }
        .listStyle(.plain)
        .searchable(text: $libraryText, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search Your Library")
        .navigationTitle("Your Library")
        .task(id: request) { [request] in
            catalog.connect(to: music)
            if !request.text.isEmpty { do { try await Task.sleep(for: .milliseconds(250)) } catch { return } }
            await catalog.load(page: "Library", query: encodeJSON([
                "filter": request.filter, "sort": request.sort, "text": request.text,
            ], sorted: true))
        }
        .refreshable { await catalog.refresh() }
        .overlay {
            if catalog.error != nil || catalog.loading && !catalog.loaded {
                CatalogPlaceholder(catalog: catalog, hasContent: libraryText.isEmpty && catalog.error == nil, showsEmpty: false)
            }
        }
    }

    private var request: Request { Request(filter: libraryFilter, sort: librarySort, text: libraryText) }
    private var items: [[String: Any]] {
        libraryText.isEmpty ? catalog.rows.filter { $0["browseKind"] as? String != "liked" } : catalog.rows
    }

    private struct Request: Equatable {
        let filter: String
        let sort: String
        let text: String
    }

    private func libraryLink(_ page: String, _ subtitle: String, kind: ArtKind = .other, symbol: String? = nil) -> AnyView {
        AnyView(NavigationLink(value: Route.page(page)) {
            LibraryRow(title: page, subtitle: subtitle, kind: kind, symbol: symbol)
        }
        .listRowSeparator(.hidden))
    }
}

/// A row label in the Library tab: icon tile, title and a short description.
struct LibraryRow: View {
    let title: String
    let subtitle: String
    let kind: ArtKind
    var symbol: String? = nil
    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(item: ["name": title], kind: kind, size: 52, symbol: symbol)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(.primary).font(.body.weight(.medium))
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}
