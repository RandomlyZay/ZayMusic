import SwiftUI

struct SongRow: View {
    @EnvironmentObject private var music: Music
    let song: [String: Any]
    var context = SongMenu.Context()
    var selected: Bool?
    let play: () -> Void

    private var id: String { song["id"] as? String ?? "unknown" }
    private var download: [String: Any]? { song["download"] as? [String: Any] }
    private var state: String { download?["state"] as? String ?? "" }
    private var current: Bool { id == music.currentSong["id"] as? String }

    var body: some View {
        Button(action: play) {
            HStack(spacing: 12) {
                if let selected {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title3).foregroundStyle(selected ? Theme.accent : Color.secondary)
                }
                ArtworkView(item: song, size: 48)
                VStack(alignment: .leading, spacing: 3) {
                    Text(rowTitle(song))
                        .foregroundStyle(current ? Theme.accent : Color.primary)
                        .lineLimit(1)
                    subtitle
                }
                Spacer(minLength: 8)
                if let download, state != "ready" { DownloadRowStatus(download: download, state: state) }
            }
            .contentShape(Rectangle())
            .contextMenu { SongMenu(song: song, context: context) }
        }
        .buttonStyle(.plain)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
        .accessibilityIdentifier("row-\(id)")
        .accessibilityAddTraits(selected == true ? .isSelected : [])
        .accessibilityValue(song["playlistIndex"].map { "Playlist position \(($0 as? Int ?? 0) + 1)" } ?? "")
        .swipeActions(edge: .leading) {
            if song["queueLane"] == nil {
                Button { music.action("playNext", song) } label: { Label("Play next", systemImage: "text.line.first.and.arrowtriangle.forward") }
                    .tint(Theme.accent)
            }
        }
        .swipeActions(edge: .trailing) {
            if song["queueLane"] != nil {
                Button(role: .destructive) { music.queueAction("remove", row: song) } label: {
                    Label("Remove from queue", systemImage: "minus.circle")
                }
            }
        }
    }

    private var subtitle: some View {
        HStack(spacing: 5) {
            if id.hasPrefix("yt:") {
                Text("Preview")
                    .font(.caption2.bold()).foregroundStyle(.primary)
                    .padding(.horizontal, 4).padding(.vertical, 1)
                    .background(Color.white.opacity(0.15), in: RoundedRectangle(cornerRadius: 3))
            }
            if state == "ready" {
                Image(systemName: "arrow.down.circle.fill").font(.caption).foregroundStyle(Theme.accent)
                    .accessibilityLabel("Downloaded")
            }
            Text(rowSubtitle(song, kind: "songs")).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

private struct DownloadRowStatus: View {
    let download: [String: Any]
    let state: String

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            Text(state.capitalized).font(.caption)
            if let value = download["progress"] as? Double, ["downloading", "queued"].contains(state) {
                ProgressView(value: value).frame(width: 54)
            }
            if let error = download["error"] as? String { Text(error).font(.caption2).foregroundStyle(.orange) }
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: 140, alignment: .trailing)
    }
}

struct CollectionRow: View {
    @EnvironmentObject private var router: Router
    let item: [String: Any]
    let kind: String
    let page: String
    var libraryItem = false

    var body: some View {
        Button { router.openCollection(kind, row: item) } label: {
            HStack(spacing: 12) {
                ArtworkView(item: item, kind: ArtKind(catalogKind: kind), size: libraryItem ? 52 : 48)
                VStack(alignment: .leading, spacing: 3) {
                    Text(rowTitle(item)).foregroundStyle(.primary).lineLimit(1)
                    Text(rowSubtitle(item, kind: kind)).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
            .contextMenu {
                if !libraryItem { CollectionMenu(item: item, kind: kind, page: page) }
            }
        }
        .buttonStyle(.plain)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
        .accessibilityIdentifier("\(libraryItem ? "library-item" : "row")-\(item["id"] as? String ?? "unknown")")
    }
}
