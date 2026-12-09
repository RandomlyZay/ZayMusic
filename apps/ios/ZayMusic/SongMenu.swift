import SwiftUI

struct SongMenu: View {
    struct Context {
        var page = ""
        var playlistCount: Int?
    }

    @EnvironmentObject private var music: Music
    @EnvironmentObject private var router: Router
    @EnvironmentObject private var presenter: Presenter
    @Environment(\.presentationHost) private var host
    let song: [String: Any]
    var context = Context()

    var body: some View {
        let id = song["id"] as? String ?? ""
        let preview = id.hasPrefix("yt:")
        let download = song["download"] as? [String: Any]
        let state = download?["state"] as? String ?? ""
        if !id.isEmpty {
            Button { presenter.present(.playlist(PlaylistSelection(song: song)), from: host) } label: {
                Label("Add to playlist", systemImage: "text.badge.plus")
            }
            if let count = context.playlistCount, song["playlistId"] != nil {
                PlaylistTrackActions(song: song, count: count)
            }
            Button { music.action("playNext", song) } label: { Label("Play next", systemImage: "text.line.first.and.arrowtriangle.forward") }
            Button { music.action("playLast", song) } label: { Label("Play last in priority queue", systemImage: "text.line.last.and.arrowtriangle.forward") }
            if let album = albumLink(song) {
                Button { router.openCollection("albums", row: album) } label: { Label("Go to album", systemImage: "opticaldisc") }
            }
            if let artist = artistLink(song) {
                Button { router.openCollection("artists", row: artist) } label: { Label("Go to artist", systemImage: "person.crop.circle") }
            }
            Button { music.action("playLast", song) } label: { Label("Add to queue", systemImage: "text.append") }
            if context.page == "Queue" { QueueRowActions(song: song) }
            if preview {
                Button { music.action("acquire", song) } label: { Label("Add to library", systemImage: "plus.circle") }
            } else {
                let liked = present(song["starred"]) || context.page == "Liked Songs"
                Button { Task { await music.library(liked ? "unsave" : "save", item: song, kind: "songs") } } label: {
                    Label(liked ? "Remove from Liked Songs" : "Add to Liked Songs", systemImage: liked ? "heart.slash" : "heart")
                }
                if download == nil {
                    Button { music.action("download", song) } label: { Label("Download", systemImage: "arrow.down.circle") }
                }
                Button { presenter.present(.tags(song), from: host) } label: { Label("Edit tags…", systemImage: "tag") }
            }
            if download != nil { DownloadSongActions(song: song, state: state) }
            if !preview {
                Button(role: .destructive) { presenter.confirm(.deleteSong(song), from: host) } label: {
                    Label("Delete from server…", systemImage: "trash")
                }
            }
        }
    }
}

private struct PlaylistTrackActions: View {
    @EnvironmentObject private var music: Music
    let song: [String: Any]
    let count: Int

    var body: some View {
        let index = song["playlistIndex"] as? Int ?? 0
        Button { Task { await music.editPlaylistTrack("move", row: song, count: count, delta: -1) } } label: {
            Label("Move up in playlist", systemImage: "arrow.up")
        }
        .disabled(index == 0)
        Button { Task { await music.editPlaylistTrack("move", row: song, count: count, delta: 1) } } label: {
            Label("Move down in playlist", systemImage: "arrow.down")
        }
        .disabled(index >= count - 1)
        Button(role: .destructive) { Task { await music.editPlaylistTrack("remove", row: song, count: count) } } label: {
            Label("Remove from playlist", systemImage: "minus.circle")
        }
    }
}

private struct DownloadSongActions: View {
    @EnvironmentObject private var music: Music
    let song: [String: Any]
    let state: String

    var body: some View {
        if ["queued", "downloading"].contains(state) {
            Button { music.action("cancelDownload", song) } label: { Label("Cancel download", systemImage: "xmark.circle") }
        }
        if ["failed", "cancelled"].contains(state) {
            Button { music.action("download", song) } label: { Label("Retry download", systemImage: "arrow.clockwise") }
        }
        Button(role: .destructive) { music.action("removeDownload", song) } label: { Label("Remove download", systemImage: "trash") }
    }
}

struct QueueRowActions: View {
    @EnvironmentObject private var music: Music
    let song: [String: Any]
    var first = false
    var last = false

    var body: some View {
        Button { music.queueAction("move", row: song, delta: -1) } label: { Label("Move up", systemImage: "arrow.up") }
            .disabled(first)
        Button { music.queueAction("move", row: song, delta: 1) } label: { Label("Move down", systemImage: "arrow.down") }
            .disabled(last)
        Button(role: .destructive) { music.queueAction("remove", row: song) } label: { Label("Remove from queue", systemImage: "minus.circle") }
    }
}
