import SwiftUI

struct SongRow: View {
    struct TrailingAction {
        let title: String
        let action: () -> Void
    }

    @Environment(Music.self) private var music
    let song: [String: Any]
    var context = SongMenu.Context()
    var selected: Bool?
    var trackNumber: Int?
    var trailingAction: TrailingAction?
    var featured = false
    let play: () -> Void

    private var id: String { song["id"] as? String ?? "unknown" }
    private var current: Bool { id == music.currentSong["id"] as? String }

    var body: some View {
        HStack(spacing: 4) {
            playButton
            LabelSongButton(song: song)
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
            if let trailingAction {
                Button(role: .destructive, action: trailingAction.action) {
                    Label(trailingAction.title, systemImage: "minus.circle")
                }
            } else {
                SongLikeButton(song: song, context: context).tint(Theme.accent)
            }
        }
    }

    private var playButton: some View {
        Button(action: play) {
            SongRowContent(song: song, selected: selected, trackNumber: trackNumber, current: current, featured: featured)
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
            if canStartSongRadio(song) {
                Button("Start Radio") { music.startSongRadio(song) }
            }
            SongLikeButton(song: song, context: context)
            SongListenLaterButton(song: song)
        }
    }

    private var accessibilityStatus: String {
        var details: [String] = []
        if current { details.append(music.playing ? "Now playing" : "Paused") }
        if let index = song["playlistIndex"] as? Int { details.append("Label position \(index + 1)") }
        return details.joined(separator: ", ")
    }
}

private struct SongRowContent: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let song: [String: Any]
    let selected: Bool?
    let trackNumber: Int?
    let current: Bool
    let featured: Bool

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
                ArtworkView(item: song, size: featured ? (typeSize.isAccessibilitySize ? 56 : 84) : 48)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(rowTitle(song))
                        .font(featured ? .title3.bold() : .body)
                        .foregroundStyle(current ? Theme.accent : Color.primary)
                        .lineLimit(featured || typeSize.isAccessibilitySize ? 2 : 1)
                    if current { PlayingIndicator().font(.caption) }
                }
                subtitle
                if typeSize.isAccessibilitySize { duration }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !typeSize.isAccessibilitySize { duration }
        }
    }

    private var subtitle: some View {
        Text(song["artist"] as? String ?? "")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
    }

    @ViewBuilder private var duration: some View {
        if trackNumber != nil, let seconds = (song["duration"] as? NSNumber)?.doubleValue, seconds > 0 {
            Text(clockText(seconds))
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

struct LabelSongButton: View {
    @Environment(Music.self) private var music
    @EnvironmentObject private var presenter: Presenter
    @Environment(\.presentationHost) private var host
    let song: [String: Any]

    var player = false

    var body: some View {
        let match = music.savedSongs.match(song)
        let saved = match != nil
        Button {
            presenter.present(.playlist(PlaylistSelection(song: match ?? music.listenLater.canonical(song))), from: host)
        } label: {
            Image(systemName: saved ? "checkmark.circle.fill" : "plus.circle")
                .font(player ? .title2 : .title3)
                .foregroundStyle(saved ? Theme.accent : (player ? Color.white : Color.secondary))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(player ? "Choose labels" : "Choose labels for \(rowTitle(song))")
        .accessibilityValue(saved ? "In library" : "Not in library")
        .accessibilityIdentifier(player ? "current-labels" : "song-labels-\(song["id"] as? String ?? "unknown")")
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
    var featured = false

    var body: some View {
        openButton
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
    }

    private var openButton: some View {
        Button { router.openCollection(kind, row: item) } label: {
            HStack(spacing: 12) {
                ArtworkView(item: item, kind: ArtKind(catalogKind: kind), size: featured ? (typeSize.isAccessibilitySize ? 56 : 84) : (libraryItem ? 52 : 48))
                VStack(alignment: .leading, spacing: 3) {
                    Text(rowTitle(item)).font(featured ? .title3.bold() : .body).foregroundStyle(.primary)
                    Text(rowSubtitle(item, kind: kind)).font(.subheadline).foregroundStyle(.secondary)
                }
                .lineLimit(featured || typeSize.isAccessibilitySize ? 2 : 1)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { CollectionMenu(item: item, kind: kind, page: page) }
        .accessibilityIdentifier("\(libraryItem ? "library-item" : "row")-\(item["id"] as? String ?? "unknown")")
    }
}
