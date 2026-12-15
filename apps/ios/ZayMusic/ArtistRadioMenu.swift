import SwiftUI

/// Spotify-style Artist Radio menu, shown next to Follow on artist pages.
struct ArtistRadioMenu: View {
    @Environment(Music.self) private var music
    @ObservedObject var catalog: Catalog

    var body: some View {
        let context = artistRadioContext(catalog.playContext, title: catalog.title)
        let waiting = music.startingStationID != nil && music.startingStationID == context?["id"] as? String
        Menu {
            choice(.artistRadio)
            choice(.libraryShuffle)
        } label: {
            Group {
                if waiting { ProgressView() }
                else { Image(systemName: ArtistRadioAction.artistRadio.systemImage) }
            }
            .font(.title3)
            .foregroundStyle(.primary)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .menuOrder(.fixed)
        .disabled(context == nil)
        .accessibilityLabel("Artist radio for \(catalog.title)")
        .accessibilityHint("Opens Artist Radio and Shuffle My Library")
        .accessibilityIdentifier("artist-radio")
    }

    private func choice(_ action: ArtistRadioAction) -> some View {
        Button {
            music.startArtistRadio(action, context: catalog.playContext, title: catalog.title,
                                   popular: catalog.rows, fallback: catalog.collectionTracks)
        } label: {
            Label(action.title, systemImage: action.systemImage)
            Text(action.detail(artist: catalog.title))
        }
        .accessibilityLabel(action.accessibilityLabel(artist: catalog.title))
        .accessibilityIdentifier(action == .artistRadio ? "artist-radio-start" : "artist-library-shuffle")
    }
}
