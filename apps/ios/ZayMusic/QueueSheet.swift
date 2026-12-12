import SwiftUI

/// Spotify-style play queue over the shared core's lanes. It edits the engine directly and
/// never loads into the shared catalog, so the tab underneath keeps its page and navigation.
///
/// One flat list backs the whole sheet: the section headings are rows too, because `onMove`
/// only moves inside one `ForEach`. `QueueLogic` turns a drag into the core's `moveItem`
/// indexes. Edit mode is always on so every song row shows its drag handle; no delete
/// controls are attached, so removal lives in the long-press menu.
struct NativeQueueSheet: View {
    @EnvironmentObject var music: Music
    @Environment(\.dismiss) private var dismiss
    @StateObject private var catalog = Catalog(page: "Queue")

    private var layout: QueueLayout { QueueLayout(rows: catalog.rows) }

    var body: some View {
        NavigationStack {
            List {
                CatalogStatusRows(catalog: catalog)
                ForEach(layout.items) { item in
                    row(item)
                        .moveDisabled(item.entry == nil)
                }
                .onMove(perform: move)
            }
            .listStyle(.plain)
            .environment(\.editMode, .constant(.active))
            .accessibilityIdentifier("queue-sheet")
            .navigationTitle("Play queue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .safeAreaInset(edge: .bottom) {
                if !music.playbackError.isEmpty { PlaybackIssue().padding(.horizontal, 12) }
            }
            .catalogLifecycle(catalog)
            .overlay { CatalogPlaceholder(catalog: catalog) }
        }
    }

    @ViewBuilder private func row(_ item: QueueSheetItem) -> some View {
        switch item {
        case .heading(.nowPlaying):
            QueueHeadingRow(title: "Now playing")
        case .nowPlaying:
            QueueNowPlayingRow()
        case .heading(.nextInQueue):
            QueueHeadingRow(title: "Next in queue", clear: clearNextInQueue)
        case .heading(.nextFrom):
            QueueHeadingRow(title: nextFromTitle)
        case .song(let entry):
            if catalog.rows.indices.contains(entry.row) {
                QueueSongRow(row: catalog.rows[entry.row], entry: entry)
            }
        case .autoplayToggle:
            QueueAutoplayRow()
        case .autoplayFooter:
            QueueAutoplayFooter(autoplay: music.autoplay, error: music.radioError)
        case .empty:
            QueueEmptyRow()
        }
    }

    private var nextFromTitle: String {
        let name = music.playContext["name"] as? String ?? ""
        return name.isEmpty ? "Next up" : "From \(name)"
    }

    private func move(_ indices: IndexSet, _ destination: Int) {
        guard let from = indices.first, let move = layout.move(from: from, to: destination) else { return }
        music.moveQueueRow(move)
    }

    private func clearNextInQueue() {
        music.clearNextInQueue(layout.priority.map { catalog.rows[$0.row] })
    }
}

private struct QueueHeadingRow: View {
    let title: String
    var clear: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .font(.headline)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            if let clear {
                Button("Clear", action: clear)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityHint("Removes every song from Next in queue")
            }
        }
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 14, leading: 16, bottom: 2, trailing: 16))
    }
}

private struct QueueNowPlayingRow: View {
    @EnvironmentObject private var music: Music

    var body: some View {
        HStack(spacing: 4) {
            details
            if music.hasCurrentSong { LabelSongButton(song: music.currentSongRow) }
        }
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 8, trailing: 12))
    }

    private var details: some View {
        HStack(spacing: 12) {
            ArtworkView(item: music.currentSong, kind: .song, size: 48)
            VStack(alignment: .leading, spacing: 2) {
                Text(music.current)
                    .font(.headline)
                    .foregroundStyle(music.currentSong.isEmpty ? Color.secondary : Theme.accent)
                    .lineLimit(1)
                if let artist = music.currentSong["artist"] as? String, !artist.isEmpty {
                    Text(artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("queue-now-playing")
        .contextMenu { SongMenu(song: music.currentSongRow) }
    }
}

private struct QueueSongRow: View {
    @EnvironmentObject private var music: Music
    let row: [String: Any]
    let entry: QueueEntry

    private var id: String { row["id"] as? String ?? "unknown" }

    var body: some View {
        HStack(spacing: 4) {
            Button { music.jumpToQueueRow(row) } label: {
                HStack(spacing: 12) {
                    ArtworkView(item: row, kind: .song, size: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(rowTitle(row)).foregroundStyle(.primary).lineLimit(1)
                        Text(row["artist"] as? String ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("queue-row-\(id)")
            .accessibilityHint("Plays this song now")
            .contextMenu {
                SongMenu(song: row, context: .init(page: "Queue"),
                         trailingAction: .init(title: "Remove from queue") { music.removeQueueRow(entry, song: row) })
            }
            .accessibilityAction(named: "Remove from queue") { music.removeQueueRow(entry, song: row) }
            LabelSongButton(song: row)
        }
        .frame(minHeight: 44)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
    }
}

private struct QueueAutoplayRow: View {
    @EnvironmentObject private var music: Music

    var body: some View {
        Toggle(isOn: Binding(get: { music.autoplay }, set: { music.setAutoplay($0) })) {
            Text("Autoplay")
                .font(.headline)
                .foregroundStyle(.primary)
        }
        .tint(Theme.accent)
        .frame(minHeight: 44)
        .accessibilityIdentifier("queue-autoplay")
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 14, leading: 16, bottom: 4, trailing: 16))
    }
}

private struct QueueAutoplayFooter: View {
    let autoplay: Bool
    let error: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Plays similar songs when the queue ends.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if autoplay && !error.isEmpty {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("queue-radio-error")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 24, trailing: 16))
    }
}

private struct QueueEmptyRow: View {
    var body: some View {
        Text("Nothing queued")
            .foregroundStyle(.secondary)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 8, trailing: 16))
    }
}

extension Music {
    /// A drag in the queue sheet. The core validates both positions, so a stale drag is a no-op.
    func moveQueueRow(_ move: QueueMove) {
        _ = command(move.command)
    }

    /// Removes one queued row, with Undo that puts it back where it was.
    func removeQueueRow(_ entry: QueueEntry, song: [String: Any]) {
        let removal: [String: Any] = entry.lane == .priority
            ? ["op": "removeSecondary", "index": entry.queueIndex]
            : ["op": "remove", "index": entry.queueIndex]
        guard !command(removal).isEmpty else { return }
        toasts.show("Removed from queue", style: .success, undo: { [weak self] in
            self?.restoreQueueRows([song], lane: entry.lane, from: entry.position)
        })
    }

    /// Empties "Next in queue" and offers Undo, which restores the songs in their order.
    func clearNextInQueue(_ songs: [[String: Any]]) {
        guard !songs.isEmpty, !command(["op": "clearSecondary"]).isEmpty else { return }
        toasts.show("Next in queue cleared", style: .success, undo: { [weak self] in
            self?.restoreQueueRows(songs, lane: .priority, from: 0)
        })
    }

    /// Restores songs in display order: each one lands after the one before it.
    func restoreQueueRows(_ songs: [[String: Any]], lane: QueueLane, from start: Int) {
        for (offset, song) in songs.enumerated() {
            guard !command(["op": "restore", "song": song, "lane": lane.rawValue, "to": start + offset]).isEmpty else { return }
        }
    }
}
