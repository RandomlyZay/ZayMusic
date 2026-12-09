import SwiftUI

/// Let the OS provide the Liquid Glass surface and positioning on iOS 26/27.
/// Earlier iOS releases retain a native material inset in each navigation stack.
struct SystemTabPlayer: ViewModifier {
    let open: () -> Void
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.tabViewBottomAccessory {
                MiniPlayer(usesSystemBackground: true, open: open)
            }
        } else {
            content
        }
    }
}

struct LegacyPlayerInset: ViewModifier {
    let open: () -> Void
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
        } else {
            content.safeAreaInset(edge: .bottom) { MiniPlayer(open: open) }
        }
    }
}

/// Like / Unlike for library songs; previews offer Add to library instead (no likes for previews).
struct CurrentSongSaveButton: View {
    @EnvironmentObject var music: Music
    var size: Font = .title3
    var body: some View {
        let song = music.currentSongRow
        let id = song["id"] as? String ?? ""
        if id.hasPrefix("yt:") {
            Button { music.action("acquire", song) } label: {
                Image(systemName: "plus.circle").font(size).frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Add to library")
            .accessibilityIdentifier("current-acquire")
        } else if !id.isEmpty {
            let liked = present(song["starred"])
            Button { Task { await music.library(liked ? "unsave" : "save", item: song, kind: "songs") } } label: {
                Image(systemName: liked ? "heart.fill" : "heart").font(size)
                    .foregroundStyle(liked ? Theme.accent : Color.primary)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(liked ? "Remove from Liked Songs" : "Add to Liked Songs")
            .accessibilityIdentifier("current-like")
        }
    }
}

/// Compact player docked above the tab bar inside each tab's safe area.
struct MiniPlayer: View {
    @EnvironmentObject var music: Music
    var usesSystemBackground = false
    let open: () -> Void

    @ViewBuilder var body: some View {
        if usesSystemBackground {
            controls.padding(.horizontal, 12)
        } else {
            controls
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Button(action: open) {
                HStack(spacing: 10) {
                    ArtworkView(item: music.currentSong, kind: .song, size: 40)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(music.current).font(.subheadline.weight(.semibold)).lineLimit(1)
                        if !music.playbackError.isEmpty {
                            Text(music.playbackError).font(.caption).foregroundStyle(.orange).lineLimit(1)
                        } else if let artist = music.currentSong["artist"] as? String, !artist.isEmpty {
                            Text(artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Now playing: \(music.current)")
            .accessibilityHint("Opens the player")
            .accessibilityIdentifier("mini-player")
            CurrentSongSaveButton()
            Button {
                music.playing ? music.pause() : music.resume()
            } label: {
                Image(systemName: music.playing ? "pause.fill" : "play.fill").font(.title3).frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(music.playing ? "Pause" : "Play")
            Button { music.advance() } label: {
                Image(systemName: "forward.fill").font(.title3).frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Next track")
        }
        .padding(.leading, 8)
        .padding(.vertical, 6)
        .overlay(alignment: .bottom) {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                ProgressView(value: music.progressFraction)
                    .tint(.white)
                    .scaleEffect(x: 1, y: 0.6, anchor: .bottom)
                    .padding(.horizontal, 10)
                    .accessibilityHidden(true)
            }
        }
    }
}
