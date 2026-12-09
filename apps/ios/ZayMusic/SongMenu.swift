import SwiftUI

struct SongMenu: View {
    struct Context {
        var page = ""
        var playlistCount: Int?
        var collection: CollectionRef?

        @MainActor
        func removal(for song: [String: Any], music: Music) -> SongRow.TrailingAction? {
            if song["queueLane"] != nil {
                return .init(title: "Remove from queue") { music.queueAction("remove", row: song) }
            }
            if let count = playlistCount, song["playlistId"] != nil {
                return .init(title: "Remove from this playlist") {
                    Task { await music.editPlaylistTrack("remove", row: song, count: count) }
                }
            }
            return nil
        }
    }

    @EnvironmentObject private var music: Music
    @EnvironmentObject private var router: Router
    @EnvironmentObject private var presenter: Presenter
    @Environment(\.presentationHost) private var host
    let song: [String: Any]
    var context = Context()
    var trailingAction: SongRow.TrailingAction?

    private var preview: Bool { (song["id"] as? String ?? "").hasPrefix("yt:") }

    var body: some View {
        if !((song["id"] as? String ?? "").isEmpty) {
            Section { queueActions }
            Section { libraryActions }
            Section { destinations }
            if let action = trailingAction ?? context.removal(for: song, music: music) {
                Section {
                    Button(role: .destructive, action: action.action) {
                        Label(action.title, systemImage: "minus.circle")
                    }
                }
            }
            if !preview { Section { editMenu } }
        }
    }

    private var queueActions: some View {
        Group {
            Button { music.action("playNext", song) } label: {
                Label("Play next", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            Button { music.action("playLast", song) } label: {
                Label("Add to queue", systemImage: "text.append")
            }
        }
    }

    private var libraryActions: some View {
        Group {
            if !preview { SongLikeButton(song: song, context: context) }
            Button { presenter.present(.playlist(PlaylistSelection(song: song)), from: host) } label: {
                Label("Add to playlist", systemImage: "text.badge.plus")
            }
            if preview {
                Button { music.action("acquire", song) } label: {
                    Label("Add to server", systemImage: "plus.circle")
                }
                .disabled(music.acquisitionState(for: song) != nil)
            } else {
                DownloadSongActions(song: song)
            }
        }
    }

    private var destinations: some View {
        Group {
            if let album = albumLink(song), !isCurrentCollection("albums", item: album) {
                Button { router.openCollection("albums", row: album) } label: {
                    Label("Go to album", systemImage: "opticaldisc")
                }
            }
            if let artist = artistLink(song), !isCurrentCollection("artists", item: artist) {
                Button { router.openCollection("artists", row: artist) } label: {
                    Label("Go to artist", systemImage: "person.crop.circle")
                }
            }
        }
    }

    private func isCurrentCollection(_ kind: String, item: [String: Any]) -> Bool {
        context.collection.map { $0.kind == kind && $0.id == item["id"] as? String } ?? false
    }

    private var editMenu: some View {
        Menu {
            Button { presenter.present(.tags(song), from: host) } label: {
                Label("Edit tags", systemImage: "tag")
            }
            Button(role: .destructive) { presenter.confirm(.deleteSong(song), from: host) } label: {
                Label("Delete from server", systemImage: "trash")
            }
        } label: {
            Label("Edit", systemImage: "pencil")
        }
    }
}

struct SongLikeButton: View {
    @EnvironmentObject private var music: Music
    let song: [String: Any]
    let context: SongMenu.Context

    var body: some View {
        let liked = present(song["starred"]) || context.page == "Liked Songs"
        Button { Task { await music.library(liked ? "unsave" : "save", item: song, kind: "songs") } } label: {
            Label(liked ? "Unlike" : "Like", systemImage: liked ? "heart.slash" : "heart")
        }
    }
}

private struct DownloadSongActions: View {
    @EnvironmentObject private var music: Music
    @EnvironmentObject private var downloads: DownloadStates
    let song: [String: Any]

    var body: some View {
        let mark = downloads.mark(song)
        if mark?.active == true {
            Button { music.action("cancelDownload", song) } label: {
                Label("Cancel download", systemImage: "xmark.circle")
            }
        } else {
            if mark?.ready != true {
                let retry = mark?.failed == true || mark?.state == "cancelled"
                Button { music.action("download", song) } label: {
                    Label(retry ? "Retry download" : "Download", systemImage: retry ? "arrow.clockwise" : "arrow.down.circle")
                }
            }
            if mark != nil {
                Button(role: .destructive) { music.action("removeDownload", song) } label: {
                    Label("Remove download", systemImage: "trash")
                }
            }
        }
    }
}
