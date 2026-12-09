import SwiftUI

struct CollectionMenu: View {
    @EnvironmentObject private var music: Music
    @EnvironmentObject private var presenter: Presenter
    @Environment(\.presentationHost) private var host
    let item: [String: Any]
    let kind: String
    var page = ""
    var songs: [[String: Any]]?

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
            Button {
                if let songs { music.playCollection(songs, context: collection) }
                else { music.playShortcut(collection) }
            } label: { Label("Play", systemImage: "play.fill") }
            .disabled(songs?.isEmpty == true)
            if album { shuffleButton("Shuffle", density: "off", symbol: "shuffle") }
            Button { enqueue(last: false) } label: {
                Label("Play next", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            .disabled(songs?.isEmpty == true)
            Button { enqueue(last: true) } label: {
                Label("Add to queue", systemImage: "text.append")
            }
            .disabled(songs?.isEmpty == true)
            Menu {
                shuffleButton("A few new songs", density: "sparse", symbol: "sparkles")
                shuffleButton("Lots of new songs", density: "dense", symbol: "sparkles")
            } label: { Label("Shuffle with new songs", systemImage: "sparkles") }
            .disabled(songs?.isEmpty == true)
        }
    }

    private var collectionActions: some View {
        Group {
            if kind == "newAlbums" {
                Button { Task { await music.library("acquireAlbum", item: collection, kind: kind) } } label: {
                    Label("Add to server", systemImage: "plus.circle")
                }
            } else {
                CollectionDownloadActions(kind: kind, item: collection, songs: songs)
            }
            if album || kind == "playlists" {
                Button {
                    withSongs { songs in
                        presenter.present(.playlist(PlaylistSelection(songs: songs)), from: host)
                    }
                } label: { Label("Add to playlist", systemImage: "text.badge.plus") }
                .disabled(songs?.isEmpty == true)
            }
        }
    }

    @ViewBuilder private var managementActions: some View {
        if kind == "albums" || kind == "artists" {
            let saved = present(item["starred"]) || page == (kind == "albums" ? "Albums" : "Artists")
            Button { Task { await music.library(saved ? "unsave" : "save", item: collection, kind: kind) } } label: {
                if kind == "albums" {
                    Label(saved ? "Remove from Your Library" : "Save to Your Library", systemImage: saved ? "minus.circle" : "plus.circle")
                } else {
                    Label(saved ? "Unfollow" : "Follow", systemImage: saved ? "person.badge.minus" : "person.badge.plus")
                }
            }
        } else if kind == "playlists" {
            Button { presenter.editPlaylist(id: id, name: rowTitle(item), from: host) } label: {
                Label("Rename playlist", systemImage: "pencil")
            }
            Button(role: .destructive) { presenter.confirm(.deletePlaylist(id), from: host) } label: {
                Label("Delete playlist", systemImage: "trash")
            }
        }
    }

    private func enqueue(last: Bool) {
        if let songs { music.enqueue(songs, last: last, showCount: true) }
        else { music.enqueueCollection(kind, row: collection, last: last) }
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

private struct CollectionDownloadActions: View {
    @EnvironmentObject private var music: Music
    @EnvironmentObject private var states: DownloadStates
    let kind: String
    let item: [String: Any]
    let songs: [[String: Any]]?

    var body: some View {
        let downloadable = songs.map(downloadableRows)
        let ready = downloadable.map { collectionDownload($0, marks: states.marks) == .ready } ?? false
        let canRemove = downloadable?.contains { states.mark($0) != nil } ?? !states.marks.isEmpty

        if !ready, downloadable?.isEmpty != true {
            Button {
                if let downloadable { music.downloadSongs(downloadable) }
                else { music.downloadCollection(kind, row: item) }
            } label: { Label("Download", systemImage: "arrow.down.circle") }
        }
        if canRemove {
            Button(role: .destructive) {
                Task { await music.removeCollectionDownloads(kind, item: item, songs: downloadable) }
            } label: { Label("Remove download", systemImage: "trash") }
        }
    }
}

extension Music {
    fileprivate func removeCollectionDownloads(_ kind: String, item: [String: Any], songs: [[String: Any]]?) async {
        guard let downloads, let id = item["id"] as? String else {
            toasts.show("Downloads are unavailable.", style: .error)
            return
        }
        do {
            let rows: [[String: Any]]
            if let songs { rows = songs }
            else { rows = try await collectionSongs(kind, id: id) }
            let ids = Set(downloadableRows(rows).compactMap { $0["id"] as? String })
                .filter { downloadStates.marks[$0] != nil }
            guard !ids.isEmpty else {
                toasts.show("No downloads to remove.", style: .info)
                return
            }
            var failed = 0
            for id in ids {
                do { try await downloads.remove(id) }
                catch { failed += 1 }
            }
            if failed == 0 { toasts.show("Downloads removed", style: .success) }
            else { toasts.show("Could not remove \(failed) of \(ids.count) downloads.", style: .error) }
        } catch {
            toasts.show("Could not load this collection. Check the connection and retry.", style: .error)
        }
    }
}
