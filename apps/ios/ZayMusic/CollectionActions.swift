import SwiftUI

struct CollectionActionsButton: View {
    @State private var showing = false
    @State private var actionAfterDismissal: (() -> Void)?
    let catalog: Catalog

    var body: some View {
        Button { showing = true } label: {
            Image(systemName: "ellipsis").foregroundStyle(.primary).frame(width: 44, height: 44)
        }
        .accessibilityLabel("Collection actions")
        .accessibilityIdentifier("collection-actions")
        .sheet(isPresented: $showing, onDismiss: {
            let action = actionAfterDismissal
            actionAfterDismissal = nil
            action?()
        }) {
            CollectionActionsSheet(catalog: catalog) { action in
                actionAfterDismissal = action
                showing = false
            }
            .toastOverlay()
        }
    }
}

private struct CollectionActionsSheet: View {
    @EnvironmentObject private var music: Music
    @EnvironmentObject private var router: Router
    @EnvironmentObject private var presenter: Presenter
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var catalog: Catalog
    let choose: (@escaping () -> Void) -> Void

    var body: some View {
        NavigationStack {
            List {
                if catalog.page == "Playlists" {
                    Button { choose { presenter.editPlaylist(from: .tab) } } label: { Label("New playlist", systemImage: "plus") }
                }
                if let collection = catalog.collection, collection.kind == "playlists" {
                    Button { choose { router.open(.page("Playlists")) } } label: { Label("All playlists", systemImage: "music.note.list") }
                    Button { choose { presenter.editPlaylist(id: collection.id, name: catalog.title, from: .tab) } } label: {
                        Label("Rename playlist", systemImage: "pencil")
                    }
                    Button(role: .destructive) { choose { presenter.confirm(.deletePlaylist(collection.id), from: .tab) } } label: {
                        Label("Delete playlist", systemImage: "trash")
                    }
                }
                Button { choose { music.downloadSongs(catalog.downloadable) } } label: { Label("Download all", systemImage: "arrow.down.circle") }
                    .disabled(catalog.downloadable.isEmpty)
                if catalog.page == "Downloads" { RemoveAllDownloadsButton() }
                Section("Shuffle") {
                    shuffleButton("Shuffle songs", density: "off", symbol: "shuffle")
                    shuffleButton("Fresh songs · sparse", density: "sparse", symbol: "sparkles")
                    shuffleButton("Fresh songs · dense", density: "dense", symbol: "sparkles")
                }
                .disabled(catalog.playable.isEmpty)
            }
            .navigationTitle("Collection actions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Cancel") { dismiss() } }
        }
        .presentationDetents([.medium, .large])
    }

    private func shuffleButton(_ title: String, density: String, symbol: String) -> some View {
        Button { choose { music.shuffle(density, songs: catalog.playable, context: catalog.playContext) } } label: {
            Label(title, systemImage: symbol)
        }
    }
}

private struct RemoveAllDownloadsButton: View {
    @EnvironmentObject private var music: Music
    @State private var confirming = false

    var body: some View {
        Button(role: .destructive) { confirming = true } label: { Label("Remove all downloads", systemImage: "trash") }
            .confirmationDialog("Remove all offline downloads?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Remove all downloads", role: .destructive) { music.removeAllDownloads() }
            }
    }
}
