import SwiftUI

/// Compact Spotify-like artist header: a circular portrait from the context,
/// the artist name and real facts, then Follow, menu, Shuffle and green Play.
struct ArtistHero: View {
    @ObservedObject var catalog: Catalog
    let entries: [CatalogRow]
    let editOrder: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    private var meta: String {
        artistMetaText(context: catalog.context, hasCopy: catalog.hasCollectionCopy,
                       releaseCount: catalog.artistAlbums.count + catalog.artistSingles.count,
                       songCount: catalog.rows.count,
                       pending: catalog.extra["artistReleasesPending"] as? Bool == true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            portraitAndTitle
            ArtistHeroActions(catalog: catalog, entries: entries, editOrder: editOrder)
        }
        .padding(.top, 8)
        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
        .listRowSeparator(.hidden)
    }

    @ViewBuilder private var portraitAndTitle: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 10) {
                portrait
                titleBlock
            }
        } else {
            HStack(alignment: .center, spacing: 14) {
                portrait
                titleBlock
            }
        }
    }

    private var portrait: some View {
        ArtworkView(item: catalog.context, kind: .artist, size: typeSize.isAccessibilitySize ? 72 : 96)
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(catalog.title)
                .font(.title2.bold())
                .lineLimit(typeSize.isAccessibilitySize ? 3 : 2)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("artist-name")
            if !meta.isEmpty {
                Text(meta)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(typeSize.isAccessibilitySize ? 3 : 2)
                    .accessibilityIdentifier("artist-meta")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ArtistHeroActions: View {
    let catalog: Catalog
    let entries: [CatalogRow]
    let editOrder: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                secondary
                Spacer(minLength: 4)
                playback
            }
            VStack(alignment: .leading, spacing: 4) {
                secondary
                HStack {
                    Spacer(minLength: 0)
                    playback
                }
            }
        }
        .buttonStyle(.borderless)
    }

    private var secondary: some View {
        HStack(spacing: 4) {
            CollectionLibraryActions(catalog: catalog)
            if catalog.showsCollectionActions {
                CollectionPageMenu(catalog: catalog, editOrder: editOrder)
            }
        }
    }

    private var playback: some View {
        CollectionPlaybackButtons(title: catalog.title, kind: catalog.collectionKind,
                                  context: catalog.playContext, songs: catalog.collectionTracks)
    }
}
