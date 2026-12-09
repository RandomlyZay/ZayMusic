import SwiftUI
import AVKit
import UIKit

/// The system AirPlay / output route picker.
private struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .white
        view.activeTintColor = UIColor(Theme.accent)
        return view
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

struct NowPlayingView: View {
    @EnvironmentObject private var router: Router

    var body: some View {
        PlayerLayout()
            .foregroundStyle(.white)
            .background { PlayerBackground() }
            .presentationDragIndicator(.visible)
            .sheet(isPresented: $router.showsQueue) {
                NativeQueueSheet()
                    .toastOverlay()
                    .appPresentations(.queue)
            }
    }
}

private struct PlayerLayout: View {
    var body: some View {
        VStack(spacing: 8) {
            PlayerHeader()
            PlayerArtworkAndDetails()
            PlayerControls()
        }
        .padding(.horizontal, 24)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }
}

private struct PlayerHeader: View {
    @EnvironmentObject private var router: Router
    @EnvironmentObject private var music: Music
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let context = music.playContext
        let header = playerHeaderText(context: context, viaRadio: music.currentSong["viaRadio"] as? Bool == true)
        HStack(spacing: 8) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.down")
                    .font(.title3.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Close player")

            if let kind = header.collectionKind {
                Button { router.openCollection(kind, row: context) } label: {
                    PlayerHeaderLabel(header: header, isLink: true)
                }
                .accessibilityIdentifier("now-playing-source")
            } else {
                PlayerHeaderLabel(header: header, isLink: false)
            }
            PlayerSongMenu()
        }
        .buttonStyle(.plain)
    }
}

private struct PlayerHeaderLabel: View {
    let header: PlayerHeaderText
    let isLink: Bool

    var body: some View {
        VStack(spacing: 2) {
            if let caption = header.caption {
                Text(caption)
                    .font(.caption2.weight(.semibold))
                    .lineLimit(2)
                    .foregroundStyle(.white.opacity(0.82))
            }
            Text(header.title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(2)
                .foregroundStyle(isLink ? Theme.accent : .white)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private struct PlayerSongMenu: View {
    @EnvironmentObject private var music: Music

    var body: some View {
        Menu {
            SongMenu(song: music.currentSongRow)
        } label: {
            Image(systemName: "ellipsis")
                .font(.title3.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .disabled(!music.hasCurrentSong)
        .accessibilityLabel("Song actions")
        .accessibilityIdentifier("now-playing-actions")
    }
}

private struct PlayerArtworkAndDetails: View {
    @EnvironmentObject private var music: Music

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let compact = min(width, proxy.size.height * 0.68)
            if music.hasCurrentSong {
                ViewThatFits(in: .vertical) {
                    PlayerTrack(artworkSize: width)
                    PlayerTrack(artworkSize: compact)
                    ScrollView {
                        PlayerTrack(artworkSize: min(width, max(140, compact)))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            } else {
                ContentUnavailableView("Nothing playing", systemImage: "music.note", description: Text("Choose a song to start listening."))
            }
        }
    }
}

private struct PlayerTrack: View {
    @EnvironmentObject private var music: Music

    let artworkSize: CGFloat

    var body: some View {
        VStack(spacing: 12) {
            ArtworkView(item: music.currentSong, kind: .song, size: artworkSize)
                .shadow(color: .black.opacity(0.3), radius: 16, y: 8)
            PlayerDetails()
            PlayerPlaybackMessage()
        }
        .frame(maxWidth: .infinity)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct PlayerDetails: View {
    @EnvironmentObject private var music: Music

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 0) {
                PlayerTrackText(value: music.current, font: .title2.bold(), kind: "albums", row: albumLink(music.currentSong))
                if let artist = music.currentSong["artist"] as? String, !artist.isEmpty {
                    PlayerTrackText(value: artist, font: .body, kind: "artists", row: artistLink(music.currentSong))
                }
            }
            CurrentSongSaveButton()
        }
    }
}

private struct PlayerTrackText: View {
    @EnvironmentObject private var router: Router
    let value: String
    let font: Font
    let kind: String
    let row: [String: Any]?

    var body: some View {
        if let row {
            Button { router.openCollection(kind, row: row) } label: {
                title
                    .frame(minHeight: 44, alignment: kind == "albums" ? .bottomLeading : .topLeading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(value))
            .accessibilityHint(kind == "albums" ? "Opens the album" : "Opens the artist")
            .accessibilityIdentifier(kind == "albums" ? "now-playing-album" : "now-playing-artist")
        } else {
            title
        }
    }

    private var title: some View {
        PlayerMarquee(value: value, font: font)
            .foregroundStyle(row != nil ? Theme.accent : .white)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct PlayerPlaybackMessage: View {
    @EnvironmentObject private var music: Music

    var body: some View {
        if !music.playbackError.isEmpty {
            Label(music.playbackError, systemImage: "exclamationmark.triangle.fill")
                .accessibilityIdentifier("playback-error")
                .modifier(PlayerMessageStyle())
        } else if music.autoplay && !music.radioError.isEmpty {
            Label(music.radioError, systemImage: "dot.radiowaves.left.and.right")
                .accessibilityIdentifier("radio-error")
                .modifier(PlayerMessageStyle())
        }
    }
}

private struct PlayerMessageStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.footnote)
            .foregroundStyle(.white.opacity(0.82))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct CurrentSongSaveButton: View {
    @EnvironmentObject private var music: Music

    var body: some View {
        let song = music.currentSongRow
        let id = song["id"] as? String ?? ""
        if id.hasPrefix("yt:") {
            PlayerAcquireButton(song: song, acquisition: music.previewAcquisitions[id])
        } else if !id.isEmpty {
            let liked = present(song["starred"])
            Button { Task { await music.library(liked ? "unsave" : "save", item: song, kind: "songs") } } label: {
                Image(systemName: liked ? "heart.fill" : "heart")
                    .font(.title2)
                    .foregroundStyle(liked ? Theme.accent : .white)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(liked ? "Remove from Liked Songs" : "Add to Liked Songs")
            .accessibilityIdentifier("current-like")
        }
    }
}

enum PreviewAcquisition {
    case adding, queued
}

private struct PlayerAcquireButton: View {
    @EnvironmentObject private var music: Music
    let song: [String: Any]
    let acquisition: PreviewAcquisition?

    private var label: String {
        switch acquisition {
        case .adding: return "Adding to server"
        case .queued: return "Queued to add to server"
        case nil: return "Add to server"
        }
    }

    var body: some View {
        Button { music.acquirePreview(song) } label: {
            Group {
                if acquisition == .adding {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: acquisition == .queued ? "checkmark.circle.fill" : "plus.circle")
                        .font(.title2)
                        .foregroundStyle(acquisition == .queued ? Theme.accent : .white)
                }
            }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(acquisition != nil)
        .accessibilityLabel(label)
        .accessibilityIdentifier("current-acquire")
    }
}

extension Music {
    func acquirePreview(_ song: [String: Any]) {
        guard let id = song["id"] as? String, id.hasPrefix("yt:"), previewAcquisitions[id] == nil else { return }
        guard let core else { toasts.show("Cannot open local catalog.", style: .error); return }
        previewAcquisitions[id] = .adding
        let json = encodeJSON(song)
        Task {
            do {
                _ = try await Task.detached { try core.acquireSong(songJson: json) }.value
                guard self.core === core else { return }
                previewAcquisitions[id] = .queued
                toasts.show("Queued to add to your library. See Jobs for progress.", style: .info)
                changes.send(.management)
            } catch {
                guard self.core === core else { return }
                previewAcquisitions[id] = nil
                toasts.show("Could not add song to your library.", style: .error)
            }
        }
    }
}

private struct PlayerControls: View {
    @EnvironmentObject private var music: Music

    var body: some View {
        VStack(spacing: 6) {
            PlaybackScrubber()
            PlayerTransport()
            PlayerOutputControls()
        }
        .disabled(!music.hasCurrentSong)
    }
}

private struct PlaybackScrubber: View {
    @EnvironmentObject private var music: Music
    @State private var scrub: Double?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let duration = max(music.duration, 0)
            let position = min(scrub ?? music.elapsed, duration)
            VStack(spacing: 2) {
                Slider(value: Binding(get: { position }, set: { scrub = $0 }),
                       in: 0...(duration > 0 ? duration : 1), onEditingChanged: finishScrubbing)
                    .frame(minHeight: 44)
                    .tint(.white)
                    .disabled(duration == 0)
                    .accessibilityRepresentation {
                        Text("Playback position")
                            .accessibilityValue(clockText(position))
                            .accessibilityAdjustableAction { direction in
                                switch direction {
                                case .increment: music.seek(to: min(position + 15, duration))
                                case .decrement: music.seek(to: max(position - 15, 0))
                                @unknown default: break
                                }
                            }
                            .accessibilityIdentifier("playback-position")
                    }
                HStack {
                    Text(clockText(position))
                    Spacer()
                    Text("-" + clockText(duration - position))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.white.opacity(0.82))
                .accessibilityHidden(true)
            }
        }
        .onChange(of: music.playbackEpoch) { _, _ in scrub = nil }
    }

    private func finishScrubbing(_ editing: Bool) {
        guard !editing, let target = scrub else { return }
        music.seek(to: min(target, music.duration))
        scrub = nil
    }
}

private struct PlayerTransport: View {
    @EnvironmentObject private var music: Music

    var body: some View {
        HStack(spacing: 0) {
            PlayerModeButton(symbol: "shuffle", label: "Shuffle", value: music.shuffleOn ? "On" : "Off", isOn: music.shuffleOn) {
                _ = music.command(["op": "shuffle"])
            }
            Spacer(minLength: 0)
            TrackSkipButton(direction: .previous, font: .title)
            Spacer(minLength: 0)
            PlaybackToggleButton(fullSize: true)
            Spacer(minLength: 0)
            TrackSkipButton(direction: .next, font: .title)
            Spacer(minLength: 0)
            PlayerModeButton(symbol: music.repeatMode == "one" ? "repeat.1" : "repeat", label: "Repeat",
                             value: music.repeatMode == "one" ? "One track" : (music.repeatMode == "all" ? "All tracks" : "Off"),
                             isOn: music.repeatMode != "off") {
                _ = music.command(["op": "repeat"])
            }
        }
    }
}

private struct PlayerModeButton: View {
    let symbol: String
    let label: String
    let value: String
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(isOn ? Theme.accent : .white)
                .frame(width: 44, height: 44)
                .overlay(alignment: .bottom) {
                    if isOn {
                        Circle().fill(Theme.accent).frame(width: 4, height: 4).padding(.bottom, 2)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }
}

private struct PlayerOutputControls: View {
    @EnvironmentObject private var router: Router

    var body: some View {
        HStack {
            AirPlayButton().frame(width: 44, height: 44).accessibilityLabel("Audio output")
            Spacer()
            Button { router.showsQueue = true } label: {
                Image(systemName: "list.bullet")
                    .font(.title3)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Play queue")
            .accessibilityIdentifier("open-queue")
        }
    }
}
