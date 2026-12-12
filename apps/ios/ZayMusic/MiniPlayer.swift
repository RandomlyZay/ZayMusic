import SwiftUI

/// The enable switch keeps the system from reserving an empty accessory.
struct SystemTabPlayer: ViewModifier {
    @EnvironmentObject private var music: Music
    let open: () -> Void

    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            content.tabViewBottomAccessory(isEnabled: music.hasCurrentSong) {
                MiniPlayer(open: open).padding(.horizontal, 12)
            }
        } else {
            content
        }
    }
}

/// The inset keeps the tab stacks mounted while the first song loads and when the queue is cleared.
struct LegacyPlayerInset: ViewModifier {
    @EnvironmentObject private var music: Music
    let open: () -> Void

    @EnvironmentObject private var router: Router

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            if !music.playbackError.isEmpty, music.hasCurrentSong || music.failedSelection != nil,
               router.tab != .search || !router.searchPath.isEmpty {
                PlaybackIssue().padding(.horizontal, 12).padding(.bottom, 6)
            }
            if #unavailable(iOS 26.1), music.hasCurrentSong { LegacyMiniPlayer(open: open) }
        }
    }
}

private struct LegacyMiniPlayer: View {
    @EnvironmentObject private var music: Music
    let open: () -> Void

    var body: some View {
        MiniPlayer(open: open)
            .simultaneousGesture(DragGesture(minimumDistance: 36).onEnded { value in
                let x = value.translation.width
                let y = value.translation.height
                guard abs(x) >= 56, abs(x) > abs(y) * 2 else { return }
                if x < 0 { music.advance() } else { music.previous() }
            })
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding(.horizontal, 8)
            .padding(.bottom, 6)
    }
}

private struct MiniPlayer: View {
    let open: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                MiniPlayerTrack(open: open)
                TrackSkipButton(direction: .previous, font: .title3)
                PlaybackToggleButton()
                TrackSkipButton(direction: .next, font: .title3)
            }
            .padding(.leading, 8)
            .padding(.vertical, 3)
            MiniPlayerProgress()
        }
    }
}

private struct MiniPlayerTrack: View {
    @EnvironmentObject private var music: Music
    let open: () -> Void

    var body: some View {
        let artist = music.currentSong["artist"] as? String ?? ""
        Button(action: open) {
            HStack(spacing: 8) {
                ArtworkView(item: music.currentSong, kind: .song, size: 40)
                VStack(alignment: .leading, spacing: 1) {
                    Text(music.current).font(.subheadline.weight(.semibold)).lineLimit(1)
                    if !music.playbackError.isEmpty {
                        Text("Couldn’t play • Tap for options")
                            .font(.caption).foregroundStyle(.orange).lineLimit(1)
                    } else if !artist.isEmpty {
                        Text(artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(artist.isEmpty ? music.current : "\(music.current), \(artist)")
        .accessibilityHint("Opens the player")
        .accessibilityIdentifier("mini-player")
    }
}

private struct MiniPlayerProgress: View {
    @EnvironmentObject private var music: Music

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            ProgressView(value: music.progressFraction)
                .tint(.white)
                .scaleEffect(x: 1, y: 0.5, anchor: .bottom)
                .padding(.horizontal, 8)
                .accessibilityHidden(true)
        }
    }
}

struct TrackSkipButton: View {
    enum Direction {
        case previous, next
    }

    @EnvironmentObject private var music: Music
    let direction: Direction
    let font: Font

    var body: some View {
        Button {
            if direction == .previous { music.previous() } else { music.advance() }
        } label: {
            Image(systemName: direction == .previous ? "backward.fill" : "forward.fill")
                .font(font)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(direction == .previous ? "Previous track" : "Next track")
    }
}

struct PlaybackToggleButton: View {
    @EnvironmentObject private var music: Music
    var fullSize = false

    var body: some View {
        Button {
            if !music.playbackError.isEmpty { music.retryPlayback() }
            else { music.togglePlayback() }
        } label: {
            if fullSize {
                symbol
                    .frame(width: 68, height: 68)
                    .background(.white, in: Circle())
                    .contentShape(Rectangle())
            } else {
                symbol
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(!music.playbackError.isEmpty ? "Retry" : music.playing ? "Pause" : "Play")
        .accessibilityValue(music.buffering ? "Buffering" : "")
    }

    private var symbol: some View {
        let color: Color = fullSize ? .black : .primary
        return Group {
            if music.buffering {
                ProgressView().tint(color)
            } else {
                Image(systemName: !music.playbackError.isEmpty ? "arrow.clockwise" : music.playing ? "pause.fill" : "play.fill")
                    .font(fullSize ? .title.weight(.bold) : .title3)
                    .foregroundStyle(color)
            }
        }
    }
}

extension Music {
    var hasCurrentSong: Bool { !(currentSong["id"] as? String ?? "").isEmpty }
}
