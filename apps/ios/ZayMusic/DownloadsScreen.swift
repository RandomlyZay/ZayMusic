import SwiftUI

struct DownloadsScreen: View {
    @EnvironmentObject private var music: Music
    @StateObject private var catalog = Catalog(page: "Downloads")

    var body: some View {
        List {
            Label("\(ByteCountFormatter.string(fromByteCount: Int64(music.storageBytes), countStyle: .file)) stored on this iPhone", systemImage: "internaldrive")
                .font(.subheadline).foregroundStyle(.secondary).listRowSeparator(.hidden)
            CatalogStatusRows(catalog: catalog)
            CatalogRows(catalog: catalog)
        }
        .listStyle(.plain)
        .navigationTitle("Downloads")
        .toolbar { ToolbarItem(placement: .topBarTrailing) { CollectionActionsButton(catalog: catalog) } }
        .catalogLifecycle(catalog)
        .overlay { CatalogPlaceholder(catalog: catalog) }
    }
}
