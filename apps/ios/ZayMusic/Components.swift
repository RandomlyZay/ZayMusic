import SwiftUI

/// One row of capsule filters, as on Spotify's Library and Search. Tapping the active one clears it.
struct FilterChips<Value: Hashable>: View {
    let options: [(value: Value, title: String)]
    @Binding var selection: Value?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(options, id: \.value) { option in
                    FilterChip(title: option.title, selected: selection == option.value) {
                        selection = selection == option.value ? nil : option.value
                    }
                }
            }
            .padding(.horizontal, 16)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
    }
}

struct FilterChip: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(selected ? Color.black : Color.primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(selected ? Theme.accent : Theme.elevated, in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Marks the song or collection that is playing. Still while paused and with Reduce Motion.
struct PlayingIndicator: View {
    @EnvironmentObject private var music: Music
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: "waveform")
            .foregroundStyle(Theme.accent)
            .symbolEffect(.variableColor.iterative, isActive: music.playing && !reduceMotion)
            .accessibilityHidden(true)
    }
}

/// A collection in a horizontal shelf: art, title and one quiet line. Artists are round.
struct CollectionCard: View {
    @EnvironmentObject private var router: Router
    let item: [String: Any]
    let kind: String
    var subtitle: String?
    var page = ""
    var size: CGFloat = 150

    private var detail: String { subtitle ?? rowSubtitle(item, kind: kind) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            openButton
            HStack(spacing: 0) {
                if !detail.isEmpty {
                    Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                CollectionRowMenu(item: item, kind: kind, page: page)
            }
        }
        .frame(width: size)
    }

    private var openButton: some View {
        Button { router.openCollection(kind, row: item) } label: {
            VStack(alignment: kind == "artists" ? .center : .leading, spacing: 4) {
                ArtworkView(item: item, kind: ArtKind(catalogKind: kind), size: size)
                Text(rowTitle(item)).font(.subheadline.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: kind == "artists" ? .center : .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { CollectionMenu(item: item, kind: kind, page: page) }
        .accessibilityElement(children: .combine)
        .accessibilityValue(detail)
        .accessibilityIdentifier("card-\(item["id"] as? String ?? "unknown")")
    }
}

/// A titled horizontal row of cards that snaps to each card.
struct CollectionShelf: View {
    let title: String
    let items: [[String: Any]]
    let kind: String
    var page = ""
    var seeAll: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                if let seeAll {
                    Button("See all", action: seeAll)
                        .font(.subheadline).foregroundStyle(.secondary).buttonStyle(.plain)
                        .frame(minWidth: 44, minHeight: 44)
                        .accessibilityLabel("See all \(title)")
                }
            }
            .padding(.horizontal, 16)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(CatalogRow.entries(items, kind: kind)) { entry in
                        CollectionCard(item: entry.value, kind: entry.id.kind, page: page)
                    }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.horizontal, 16, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
        }
    }
}
