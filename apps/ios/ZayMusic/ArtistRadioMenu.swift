import SwiftUI

/// Spotify-style Artist Radio menu, shown next to Follow on artist pages.
struct ArtistRadioMenu: View {
    @Environment(Music.self) private var music
    @ObservedObject var catalog: Catalog

    var body: some View {
        let controls = ArtistRadioControls(context: catalog.playContext, title: catalog.title,
                                           popular: catalog.rows, fallback: catalog.collectionTracks)
        Menu {
            choice(.artistRadio, enabled: controls.canStartRadio)
            choice(.libraryShuffle, enabled: controls.canShuffleLibrary)
        } label: {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.title3)
                .foregroundStyle(.primary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Artist radio for \(catalog.title)")
        .accessibilityHint("Opens Artist Radio and Shuffle My Library")
        .accessibilityIdentifier("artist-radio")
    }

    private func choice(_ action: ArtistRadioAction, enabled: Bool) -> some View {
        Button {
            music.startArtistRadio(action, context: catalog.playContext, title: catalog.title,
                                   popular: catalog.rows, fallback: catalog.collectionTracks)
        } label: {
            Label(action.title, systemImage: action.systemImage)
        }
        .accessibilityLabel(action.accessibilityLabel(artist: catalog.title))
        .accessibilityIdentifier(action == .artistRadio ? "artist-radio-start" : "artist-library-shuffle")
        .disabled(!enabled)
    }
}
