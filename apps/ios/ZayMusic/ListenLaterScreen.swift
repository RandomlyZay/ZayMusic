import SwiftUI

private let listenLaterPlayContext: [String: Any] = ["kind": "listenLater", "id": "listen-later", "name": "Listen Later"]

func listenLaterCountText(_ count: Int) -> String {
    count == 1 ? "1 song" : "\(count) songs"
}

struct ListenLaterScreen: View {
    @EnvironmentObject private var music: Music
    @State private var query = ""

    var body: some View {
        let later = music.listenLater
        let entries = CollectionSongSort.custom.entries(later.songs, matching: query, liked: false)
        let songs = entries.map(\.value)
        List {
            if !songs.isEmpty {
                ListenLaterHeader(songs: songs, saving: later.saving)
                ForEach(entries) { entry in
                    ListenLaterSongRow(entry: entry, songs: songs)
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle("Listen Later")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Find songs")
        .refreshable { music.syncLibrary() }
        .task { if !later.loaded { music.syncLibrary() } }
        .overlay {
            if !later.loaded {
                ListenLaterStatus(sync: music.librarySync)
            } else if later.songs.isEmpty {
                ContentUnavailableView("Listen Later is empty", systemImage: "clock",
                    description: Text("Touch and hold a song and choose Add to Listen Later."))
            } else if entries.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
    }
}

private struct ListenLaterStatus: View {
    @ObservedObject var sync: LibrarySync

    var body: some View {
        if !sync.online || sync.needsRetry {
            ContentUnavailableView {
                Label("Can’t load Listen Later", systemImage: "wifi.exclamationmark")
            } description: {
                Text("Connect to your server to stream these songs.")
            } actions: {
                Button("Retry") { sync.request(refresh: true) }
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityIdentifier("listen-later-retry")
            }
        } else {
            ProgressView("Loading Listen Later…")
        }
    }
}

private struct ListenLaterHeader: View {
    @EnvironmentObject private var music: Music
    let songs: [[String: Any]]
    let saving: Bool

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(listenLaterCountText(songs.count)).font(.subheadline.weight(.semibold))
                Text("Stream now. Add a label to save it offline.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if saving { ProgressView().accessibilityLabel("Updating Listen Later") }
            Button {
                music.playRows(songs, sections: [], at: 0, context: listenLaterPlayContext)
            } label: {
                Label("Play", systemImage: "play.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 44)
                    .background(Theme.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Play Listen Later")
            .accessibilityIdentifier("listen-later-play")
        }
        .listRowSeparator(.hidden)
    }
}

private struct ListenLaterSongRow: View {
    @EnvironmentObject private var music: Music
    let entry: CatalogRow
    let songs: [[String: Any]]

    var body: some View {
        SongRow(song: entry.value, context: .init(page: "Listen Later"),
                trailingAction: .init(title: listenLaterRemoveTitle) {
                    Task { await music.setListenLater(entry.value, included: false) }
                }) {
            music.playRows(songs, sections: [], at: entry.index, context: listenLaterPlayContext)
        }
    }
}
