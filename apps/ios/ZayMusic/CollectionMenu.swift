import SwiftUI

struct CollectionMenu: View {
    @Environment(Music.self) private var music
    @EnvironmentObject private var presenter: Presenter
    @Environment(\.presentationHost) private var host
    let item: [String: Any]
    let kind: String
    var page = ""
    var songs: [[String: Any]]?
    var offline = false

    private var id: String {
        if kind == "liked" { return "liked" }
        return item["id"] as? String ?? item["browseId"] as? String ?? item["value"] as? String ?? ""
    }

    private var collection: [String: Any] {
        item.merging(["id": id, "kind": kind, "name": rowTitle(item)]) { _, value in value }
    }

    private var album: Bool { kind == "albums" || kind == "newAlbums" }

    var body: some View {
        if !id.isEmpty {
            Section { playbackActions }
            Section { collectionActions }
            Section { managementActions }
        }
    }

    private var playbackActions: some View {
        Group {
            if songs == nil {
                let shuffle = ["playlists", "liked"].contains(kind)
                Button { music.playShortcut(collection) } label: {
                    Label(shuffle ? "Shuffle" : "Play", systemImage: shuffle ? "shuffle" : "play.fill")
                }
            }
            if album { shuffleButton("Shuffle", density: "off", symbol: "shuffle") }
            Button { enqueue(last: false) } label: {
                Label("Play next", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            .disabled(songs?.isEmpty == true)
            Button { enqueue(last: true) } label: {
                Label("Add to queue", systemImage: "text.append")
            }
            .disabled(songs?.isEmpty == true)
            if ["playlists", "liked"].contains(kind) {
                Button { enqueue(last: true, mix: true) } label: {
                    Label("Shuffle into queue", systemImage: "shuffle")
                }
                .disabled(songs?.isEmpty == true)
            }
            Menu {
                shuffleButton("A few new songs", density: "sparse", symbol: "sparkles")
                shuffleButton("Lots of new songs", density: "dense", symbol: "sparkles")
            } label: { Label("Shuffle with new songs", systemImage: "sparkles") }
            .disabled(songs?.isEmpty == true)
        }
    }

    private var collectionActions: some View {
        Group {
            if kind == "newAlbums" && songs == nil {
                Button { Task { await music.library("acquireAlbum", item: collection, kind: kind) } } label: {
                    Label("Save album", systemImage: "bookmark")
                }
            }
            if (album && songs == nil) || kind == "playlists" {
                Button {
                    let selection = PlaylistSelection(collection: collection, kind: kind,
                                                      loadedSongs: offline ? [] : songs ?? [])
                    presenter.present(.playlist(selection), from: host)
                } label: { Label("Label all songs", systemImage: "tag") }
                .disabled(songs?.isEmpty == true)
            }
        }
    }

    @ViewBuilder private var managementActions: some View {
        if songs == nil && (kind == "albums" || kind == "artists") {
            let saved = present(item["starred"]) || page == (kind == "albums" ? "Albums" : "Artists")
            Button { Task { await music.updateBookmark(collection, kind: kind, saved: saved) } } label: {
                if kind == "albums" {
                    Label(saved ? "Remove saved album" : "Save album", systemImage: saved ? "bookmark.slash" : "bookmark")
                } else {
                    Label(saved ? "Unfollow" : "Follow", systemImage: saved ? "person.badge.minus" : "person.badge.plus")
                }
            }
        } else if kind == "playlists", item["readonly"] as? Bool != true {
            Button { presenter.editPlaylist(id: id, name: rowTitle(item), from: host) } label: {
                Label("Rename label", systemImage: "pencil")
            }
            Button(role: .destructive) { presenter.confirm(.deletePlaylist(id), from: host) } label: {
                Label("Delete label", systemImage: "trash")
            }
        }
    }

    private func enqueue(last: Bool, mix: Bool = false) {
        if let songs { music.enqueue(songs, last: last, showCount: true, context: collection, mix: mix) }
        else { music.enqueueCollection(kind, row: collection, last: last, mix: mix) }
    }

    private func shuffleButton(_ title: String, density: String, symbol: String) -> some View {
        Button {
            withSongs { music.shuffle(density, songs: $0, context: collection) }
        } label: { Label(title, systemImage: symbol) }
        .disabled(songs?.isEmpty == true)
    }

    private func withSongs(_ action: @escaping ([[String: Any]]) -> Void) {
        Task {
            do {
                let rows: [[String: Any]]
                if let songs { rows = playableRows(songs) }
                else { rows = try await music.collectionSongs(kind, id: id) }
                guard !rows.isEmpty else {
                    music.toasts.show("This collection has no songs.", style: .info)
                    return
                }
                action(rows)
            } catch {
                music.toasts.show("Could not load \(rowTitle(item)). Check the connection and retry.", style: .error)
            }
        }
    }
}

extension Music {
    /// A bookmark owns album tracks independently of their labels. Undo
    /// re-establishes that home for every track in its original order.
    func updateBookmark(_ item: [String: Any], kind: String, saved: Bool) async {
        let source = core
        let operation = kind == "newAlbums" ? "acquireAlbum" : (saved ? "unsave" : "save")
        guard await library(operation, item: item, kind: kind),
              source === core, kind == "albums", saved else { return }
        toasts.show("Removed saved album", style: .success) { [weak self] in
            guard let self, self.core === source else { return }
            Task { await self.library("save", item: item, kind: "albums") }
        }
    }
}
