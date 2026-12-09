import SwiftUI

struct CollectionMenu: View {
    @EnvironmentObject private var music: Music
    @EnvironmentObject private var presenter: Presenter
    @Environment(\.presentationHost) private var host
    let item: [String: Any]
    let kind: String
    var page = ""

    var body: some View {
        switch kind {
        case "albums", "artists":
            let saved = present(item["starred"]) || page == (kind == "albums" ? "Albums" : "Artists")
            Button { Task { await music.library(saved ? "unsave" : "save", item: item, kind: kind) } } label: {
                if kind == "albums" {
                    Label(saved ? "Remove from Your Library" : "Save to Your Library", systemImage: saved ? "minus.circle" : "plus.circle")
                } else {
                    Label(saved ? "Unfollow" : "Follow", systemImage: saved ? "person.badge.minus" : "person.badge.plus")
                }
            }
            if kind == "albums" { downloadButton("Download album") }
        case "newAlbums":
            Button { Task { await music.library("acquireAlbum", item: item, kind: kind) } } label: {
                Label("Add album to library", systemImage: "plus.circle")
            }
        case "playlists":
            downloadButton("Download playlist")
            if let id = item["id"] as? String {
                Button { presenter.editPlaylist(id: id, name: rowTitle(item), from: host) } label: {
                    Label("Rename playlist", systemImage: "pencil")
                }
                Button(role: .destructive) { presenter.confirm(.deletePlaylist(id), from: host) } label: {
                    Label("Delete playlist", systemImage: "trash")
                }
            }
        default:
            EmptyView()
        }
    }

    private func downloadButton(_ title: String) -> some View {
        Button { music.downloadCollection(kind, row: item) } label: { Label(title, systemImage: "arrow.down.circle") }
    }
}
