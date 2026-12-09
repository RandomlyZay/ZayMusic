import SwiftUI
import AVKit
import UIKit

/// The system AirPlay / output route picker.
struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .white
        view.activeTintColor = UIColor(Theme.accent)
        return view
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

private struct NativeGlassButton: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.buttonStyle(.glass).buttonBorderShape(.circle)
        } else {
            content.buttonStyle(.borderless)
        }
    }
}

/// Full-screen player presented as a native sheet.
struct NowPlayingView: View {
    @EnvironmentObject private var router: Router
    @EnvironmentObject var music: Music
    @Environment(\.dismiss) var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let tint = Theme.placeholder(for: rowTitle(music.currentSong)).0
        GeometryReader { proxy in
            let artworkSize = max(0, min(proxy.size.width - 48, proxy.size.height * 0.4, 360))
            if typeSize.isAccessibilitySize {
                ScrollView { player(artworkSize: artworkSize).frame(minHeight: proxy.size.height) }
            } else {
                player(artworkSize: artworkSize)
            }
        }
        .foregroundStyle(.white)
        .background(LinearGradient(colors: [tint.opacity(0.9), .black], startPoint: .top, endPoint: .center).ignoresSafeArea())
        .presentationDragIndicator(.visible)
        .sheet(isPresented: $router.showsQueue) {
            NativeQueueSheet()
                .toastOverlay()
                .appPresentations(.queue)
        }
    }

    private func player(artworkSize: CGFloat) -> some View {
        VStack(spacing: 16) {
            header
            Spacer(minLength: 0)
            ArtworkView(item: music.currentSong, kind: .song, size: artworkSize)
                .shadow(color: .black.opacity(0.5), radius: 24, y: 12)
            Spacer(minLength: 0)
            PlayerDetails()
            PlaybackScrubber()
            PlayerTransport()
            PlayerOutputControls()
            Spacer(minLength: 12)
        }
        .padding(.horizontal, 24)
        .padding(.top, 8)
    }

    private var header: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "chevron.down").font(.title3.weight(.semibold)).frame(width: 44, height: 44)
            }
            .accessibilityLabel("Close player")
            .modifier(NativeGlassButton())
            Spacer()
            Text("Now Playing").font(.subheadline.weight(.semibold))
            Spacer()
            songMenu
        }
    }

    /// The playing song's actions, like a track row's menu.
    var songMenu: some View {
        let song = music.currentSongRow
        return Menu {
            SongMenu(song: song)
        } label: {
            Image(systemName: "ellipsis").font(.title3.weight(.semibold)).frame(width: 44, height: 44)
        }
        .disabled(song.isEmpty)
        .accessibilityLabel("Song actions")
        .accessibilityIdentifier("now-playing-actions")
    }
}

private struct PlayerDetails: View {
    @EnvironmentObject private var music: Music

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(music.current).font(.title2.bold()).lineLimit(1)
                    Text(music.currentSong["artist"] as? String ?? " ").font(.body).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                CurrentSongSaveButton(size: .title2)
            }
            if !music.playbackError.isEmpty {
                Label(music.playbackError, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("playback-error")
            } else if music.autoplay && !music.radioError.isEmpty {
                Label(music.radioError, systemImage: "dot.radiowaves.left.and.right")
                    .font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("radio-error")
            }
        }
    }
}

private struct PlaybackScrubber: View {
    @EnvironmentObject private var music: Music
    @State private var scrub: Double?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let duration = max(music.duration, 1)
            VStack(spacing: 4) {
                Slider(value: Binding(get: { scrub ?? min(music.elapsed, duration) }, set: { scrub = $0 }), in: 0...duration, onEditingChanged: { editing in
                    if !editing, let target = scrub { music.seek(to: target); scrub = nil }
                })
                .tint(.white)
                .accessibilityLabel("Playback position")
                .accessibilityValue(clockText(scrub ?? music.elapsed))
                HStack {
                    Text(clockText(scrub ?? music.elapsed))
                    Spacer()
                    Text("-" + clockText(max(0, music.duration - (scrub ?? music.elapsed))))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
    }
}

private struct PlayerTransport: View {
    @EnvironmentObject private var music: Music

    var body: some View {
        HStack {
            Button { _ = music.command(["op": "shuffle"]) } label: {
                Image(systemName: "shuffle").font(.title3)
            }
            .foregroundStyle(music.shuffleOn ? Theme.accent : .white)
            .accessibilityLabel(music.shuffleOn ? "Shuffle on" : "Shuffle off")
            Spacer()
            Button { music.previous() } label: { Image(systemName: "backward.fill").font(.title) }
                .accessibilityLabel("Previous track")
            Spacer()
            Button { music.playing ? music.pause() : music.resume() } label: {
                Image(systemName: music.playing ? "pause.fill" : "play.fill")
                    .font(.title.weight(.bold))
                    .foregroundStyle(.black)
                    .frame(width: 68, height: 68)
                    .background(.white, in: Circle())
            }
            .accessibilityLabel(music.playing ? "Pause" : "Play")
            Spacer()
            Button { music.advance() } label: { Image(systemName: "forward.fill").font(.title) }
                .accessibilityLabel("Next track")
            Spacer()
            Button { _ = music.command(["op": "repeat"]) } label: {
                Image(systemName: music.repeatMode == "one" ? "repeat.1" : "repeat").font(.title3)
            }
            .foregroundStyle(music.repeatMode == "off" ? .white : Theme.accent)
            .accessibilityLabel("Repeat \(music.repeatMode)")
        }
        .buttonStyle(.plain)
    }
}

private struct PlayerOutputControls: View {
    @EnvironmentObject private var music: Music
    @EnvironmentObject private var router: Router

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "speaker.fill").font(.footnote).foregroundStyle(.secondary).accessibilityHidden(true)
            Slider(value: Binding(get: { music.volume }, set: { music.setVolume($0) }), in: 0...1)
                .tint(.white)
                .accessibilityLabel("Volume")
            AirPlayButton().frame(width: 44, height: 44).accessibilityLabel("Audio output")
            Button { router.showsQueue = true } label: {
                Image(systemName: "list.bullet").font(.title3).frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Play queue")
            .accessibilityIdentifier("open-queue")
        }
    }
}
