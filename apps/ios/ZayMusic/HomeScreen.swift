import SwiftUI

struct HomeScreen: View {
    @EnvironmentObject private var music: Music
    @EnvironmentObject private var router: Router
    @StateObject private var catalog = Catalog(page: "Home")

    var body: some View {
        List {
            if !catalog.recentContexts.isEmpty { HomeShortcuts(items: catalog.recentContexts) }
            CatalogStatusRows(catalog: catalog, hasContent: !catalog.recentContexts.isEmpty)
            CatalogRows(catalog: catalog)
        }
        .listStyle(.plain)
        .navigationTitle("Home")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { router.open(.settings) } label: {
                    Image(systemName: "gearshape")
                        .foregroundStyle(.primary)
                        .overlay(alignment: .topTrailing) {
                            if music.attentionCount > 0 { AttentionBadge(count: music.attentionCount).offset(x: 8, y: -6) }
                        }
                }
                .accessibilityLabel("Settings")
                .accessibilityValue(music.attentionCount > 0 ? "\(music.attentionCount) need attention" : "")
                .accessibilityIdentifier("open-settings")
            }
            if !catalog.playable.isEmpty {
                ToolbarItem(placement: .topBarTrailing) { CollectionActionsButton(catalog: catalog) }
            }
        }
        .catalogLifecycle(catalog)
        .overlay { CatalogPlaceholder(catalog: catalog, hasContent: !catalog.recentContexts.isEmpty) }
    }
}

private struct AttentionBadge: View {
    let count: Int

    var body: some View {
        Text(count, format: .number)
            .font(.caption2.bold().monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 4)
            .background(.red, in: Capsule())
            .accessibilityHidden(true)
    }
}

private struct HomeShortcuts: View {
    @EnvironmentObject private var music: Music
    @EnvironmentObject private var router: Router
    let items: [[String: Any]]
    /// Spotify-style Home shortcuts to the collections played most recently.
    var body: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
            ForEach(CatalogRow.entries(Array(items.prefix(8)), kind: "contexts")) { entry in
                let item = entry.value
                let source = item["kind"] as? String ?? ""
                let id = item["id"] as? String ?? "unknown"
                HStack(spacing: 0) {
                    Button { router.openCollection(source, row: item) } label: {
                        HStack(spacing: 8) {
                            ArtworkView(item: source == "liked" ? ["name": "Liked Songs"] : item, kind: source == "liked" ? .liked : ArtKind(catalogKind: source), size: 56)
                            Text(rowTitle(item)).font(.footnote.weight(.semibold)).lineLimit(2).multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(rowTitle(item))
                    .accessibilityIdentifier("shortcut-\(id)")
                    Button { music.playShortcut(item) } label: {
                        Image(systemName: "play.fill").font(.caption.weight(.bold)).foregroundStyle(.black)
                            .frame(width: 28, height: 28).background(Theme.accent, in: Circle())
                            .frame(width: 40, height: 56).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Play \(rowTitle(item))")
                    .accessibilityIdentifier("shortcut-play-\(id)")
                }
                .background(Theme.elevated, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
        }
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 8, trailing: 16))
    }

}
