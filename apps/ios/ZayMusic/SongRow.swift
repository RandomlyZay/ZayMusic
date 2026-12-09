import SwiftUI

struct SongRow: View {
    struct TrailingAction {
        let title: String
        let action: () -> Void
    }

    @EnvironmentObject private var music: Music
    let song: [String: Any]
    var context = SongMenu.Context()
    var selected: Bool?
    var trackNumber: Int?
    var trailingAction: TrailingAction?
    let play: () -> Void

    private var id: String { song["id"] as? String ?? "unknown" }
    private var preview: Bool { id.hasPrefix("yt:") }
    private var current: Bool { id == music.currentSong["id"] as? String }
    private var removal: TrailingAction? { trailingAction ?? context.removal(for: song, music: music) }

    var body: some View {
        HStack(spacing: 4) {
            playButton
            if preview { PreviewAddButton(song: song) }
            Menu {
                SongMenu(song: song, context: context, trailingAction: trailingAction)
            } label: {
                RowMenuLabel()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Song actions for \(rowTitle(song))")
            .accessibilityIdentifier("song-actions-\(id)")
        }
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 12))
        .swipeActions(edge: .leading) {
            Button { music.action("playNext", song) } label: {
                Label("Play next", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            .tint(Theme.accent)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button { music.action("playLast", song) } label: { Label("Add to queue", systemImage: "text.append") }
                .tint(.blue)
            if let removal {
                Button(role: .destructive, action: removal.action) {
                    Label(removal.title, systemImage: "minus.circle")
                }
            } else if !preview {
                SongLikeButton(song: song, context: context).tint(Theme.accent)
            }
        }
    }

    private var playButton: some View {
        Button(action: play) {
            SongRowContent(song: song, selected: selected, trackNumber: trackNumber, current: current, preview: preview)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { SongMenu(song: song, context: context, trailingAction: trailingAction) }
        .accessibilityIdentifier("row-\(id)")
        .accessibilityAddTraits(selected == true ? .isSelected : [])
        .accessibilityValue(accessibilityStatus)
        .accessibilityActions {
            Button("Play next") { music.action("playNext", song) }
            Button("Add to queue") { music.action("playLast", song) }
            if !preview { SongLikeButton(song: song, context: context) }
        }
    }

    private var accessibilityStatus: String {
        var details: [String] = []
        if current { details.append(music.playing ? "Now playing" : "Paused") }
        if let index = song["playlistIndex"] as? Int { details.append("Playlist position \(index + 1)") }
        return details.joined(separator: ", ")
    }
}

private struct SongRowContent: View {
    @EnvironmentObject private var downloads: DownloadStates
    @Environment(\.dynamicTypeSize) private var typeSize
    let song: [String: Any]
    let selected: Bool?
    let trackNumber: Int?
    let current: Bool
    let preview: Bool

    var body: some View {
        HStack(spacing: 10) {
            if let selected {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selected ? Theme.accent : Color.secondary)
                    .accessibilityHidden(true)
            }
            if let trackNumber {
                Text("\(trackNumber)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 24)
                    .accessibilityLabel("Track \(trackNumber)")
            } else {
                ArtworkView(item: song, size: 48)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(rowTitle(song))
                        .foregroundStyle(current ? Theme.accent : Color.primary)
                        .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                    if current { PlayingIndicator().font(.caption) }
                }
                subtitle
                if typeSize.isAccessibilitySize { duration }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !typeSize.isAccessibilitySize { duration }
        }
    }

    @ViewBuilder private var subtitle: some View {
        if typeSize.isAccessibilitySize && (preview || downloads.mark(song) != nil) {
            VStack(alignment: .leading, spacing: 3) {
                badges
                artist
            }
        } else {
            HStack(spacing: 5) {
                badges.fixedSize()
                artist
            }
        }
    }

    private var artist: some View {
        Text(song["artist"] as? String ?? "")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
    }

    private var badges: some View {
        HStack(spacing: 5) {
            if preview {
                Text("Preview")
                    .font(.caption2.bold())
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.white.opacity(0.15), in: RoundedRectangle(cornerRadius: 3))
            }
            if let mark = downloads.mark(song) { DownloadRowIndicator(mark: mark) }
        }
    }

    @ViewBuilder private var duration: some View {
        if trackNumber != nil, let seconds = (song["duration"] as? NSNumber)?.doubleValue, seconds > 0 {
            Text(clockText(seconds))
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

private struct DownloadRowIndicator: View {
    let mark: DownloadMark

    var body: some View {
        if mark.ready {
            Image(systemName: "arrow.down.circle.fill")
                .font(.caption)
                .foregroundStyle(Theme.accent)
                .accessibilityLabel("Downloaded")
        } else if mark.active {
            ProgressView(value: mark.progress)
                .frame(width: 32)
                .accessibilityLabel("Downloading")
        } else if mark.failed {
            Image(systemName: "exclamationmark.circle")
                .font(.caption)
                .foregroundStyle(.orange)
                .accessibilityLabel("Download failed")
        }
    }
}

struct PreviewAddButton: View {
    @EnvironmentObject private var music: Music
    let song: [String: Any]
    var size: Font = .body

    var body: some View {
        let state = music.acquisitionState(for: song)
        Button { music.action("acquire", song) } label: {
            Group {
                if state == .adding { ProgressView().tint(Theme.accent) }
                else {
                    Image(systemName: state == .queued ? "checkmark" : "plus")
                        .font(size)
                        .foregroundStyle(Theme.accent)
                }
            }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(state != nil)
        .accessibilityLabel("Add to server")
        .accessibilityValue(state == .adding ? "Adding to your server" : state == .queued ? "Queued" : "")
        .accessibilityIdentifier("song-acquire-\(song["id"] as? String ?? "unknown")")
    }
}

struct RowMenuLabel: View {
    var body: some View {
        Image(systemName: "ellipsis")
            .foregroundStyle(.secondary)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }
}

struct CollectionRow: View {
    @EnvironmentObject private var router: Router
    @Environment(\.dynamicTypeSize) private var typeSize
    let item: [String: Any]
    let kind: String
    let page: String
    var libraryItem = false

    var body: some View {
        HStack(spacing: 4) {
            openButton
            CollectionRowMenu(item: item, kind: kind, page: page)
        }
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 12))
    }

    private var openButton: some View {
        Button { router.openCollection(kind, row: item) } label: {
            HStack(spacing: 12) {
                ArtworkView(item: item, kind: ArtKind(catalogKind: kind), size: libraryItem ? 52 : 48)
                VStack(alignment: .leading, spacing: 3) {
                    Text(rowTitle(item)).foregroundStyle(.primary)
                    Text(rowSubtitle(item, kind: kind)).font(.subheadline).foregroundStyle(.secondary)
                }
                .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { CollectionMenu(item: item, kind: kind, page: page) }
        .accessibilityIdentifier("\(libraryItem ? "library-item" : "row")-\(item["id"] as? String ?? "unknown")")
    }
}

struct CollectionRowMenu: View {
    let item: [String: Any]
    let kind: String
    let page: String

    var body: some View {
        Menu {
            CollectionMenu(item: item, kind: kind, page: page)
        } label: {
            RowMenuLabel()
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Collection actions for \(rowTitle(item))")
        .accessibilityIdentifier("collection-actions-\(item["id"] as? String ?? "unknown")")
    }
}
