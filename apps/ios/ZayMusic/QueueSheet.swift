import SwiftUI

/// Spotify-style play queue over the shared core's lanes. It edits the engine directly and
/// never loads into the shared catalog, so the tab underneath keeps its page and navigation.
struct NativeQueueSheet: View {
    @EnvironmentObject var music: Music
    @Environment(\.dismiss) private var dismiss
    @StateObject private var catalog = Catalog(page: "Queue")
    private var rows: [[String: Any]] { catalog.rows }

    var body: some View {
        NavigationStack {
            List {
                Section("Now playing") {
                    HStack(spacing: 12) {
                        ArtworkView(item: music.currentSong, kind: .song, size: 48)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(music.current).font(.headline).foregroundStyle(music.currentSong.isEmpty ? Color.primary : Theme.accent).lineLimit(1)
                            if let artist = music.currentSong["artist"] as? String, !artist.isEmpty {
                                Text(artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("queue-now-playing")
                    .contextMenu { SongMenu(song: music.currentSongRow) }
                }
                lane("priority", title: "Next in queue")
                lane("main", title: "Main queue")
                CatalogStatusRows(catalog: catalog)
                if rows.isEmpty && catalog.loaded && catalog.error == nil {
                    Text("Nothing queued").foregroundStyle(.secondary)
                }
                Section {
                    Toggle("Autoplay", isOn: Binding(get: { music.autoplay }, set: { music.setAutoplay($0) })).tint(Theme.accent)
                } footer: {
                    if music.autoplay && !music.radioError.isEmpty {
                        Label(music.radioError, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                            .accessibilityIdentifier("queue-radio-error")
                    } else {
                        Text("When the queue ends, keep playing similar songs.")
                    }
                }
            }
            .accessibilityIdentifier("queue-sheet")
            .navigationTitle("Play queue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button { _ = music.command(["op": "shuffle"]) } label: { Image(systemName: "shuffle") }
                        .foregroundStyle(music.shuffleOn ? Theme.accent : Color.primary)
                        .accessibilityLabel(music.shuffleOn ? "Shuffle on" : "Shuffle off")
                    Spacer()
                    Button { _ = music.command(["op": "repeat"]) } label: {
                        Image(systemName: music.repeatMode == "one" ? "repeat.1" : "repeat")
                    }
                    .foregroundStyle(music.repeatMode == "off" ? Color.primary : Theme.accent)
                    .accessibilityLabel("Repeat \(music.repeatMode)")
                }
            }
            .catalogLifecycle(catalog)
            .overlay { CatalogPlaceholder(catalog: catalog, showsEmpty: false) }
        }
    }

    @ViewBuilder func lane(_ name: String, title: String) -> some View {
        let entries = rows.filter { $0["queueLane"] as? String == name }
        if !entries.isEmpty {
            Section(title) {
                ForEach(CatalogRow.entries(entries, kind: "songs")) { item in
                    AnyView(entry(item.value, first: item.index == 0, last: item.index == entries.count - 1))
                }
            }
        }
    }

    func entry(_ row: [String: Any], first: Bool, last: Bool) -> some View {
        let id = row["id"] as? String ?? "unknown"
        return HStack(spacing: 12) {
            Button { jump(row) } label: {
                HStack(spacing: 12) {
                    ArtworkView(item: row, kind: .song, size: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(rowTitle(row)).lineLimit(1)
                        Text(row["artist"] as? String ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("queue-row-\(id)")
            Menu {
                QueueRowActions(song: row, first: first, last: last)
                SongMenu(song: row)
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Queue actions for \(rowTitle(row))")
            .accessibilityIdentifier("queue-actions-\(id)")
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { music.queueAction("remove", row: row) } label: { Label("Remove from queue", systemImage: "minus.circle") }
        }
    }

    func jump(_ row: [String: Any]) { music.jumpToQueueRow(row) }
}
