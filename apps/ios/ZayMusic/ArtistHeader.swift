import SwiftUI

/// Show the portrait from the tapped row while the catalog loads.
struct ArtistHero: View {
    @ObservedObject var catalog: Catalog
    let entries: [CatalogRow]
    let editOrder: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    private var meta: String {
        artistMetaText(context: catalog.context, hasCopy: catalog.hasCollectionCopy,
                       releaseCount: catalog.artistAlbums.count + catalog.artistSingles.count,
                       pending: catalog.extra["artistReleasesPending"] as? Bool == true
                           || catalog.extra["artistReleasesFailed"] as? Bool == true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            portraitAndTitle
            CollectionHeroActions(catalog: catalog, entries: entries, editOrder: editOrder)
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
                .font(.title.bold())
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
