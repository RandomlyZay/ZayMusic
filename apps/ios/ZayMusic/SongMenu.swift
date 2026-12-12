import SwiftUI

struct SongMenu: View {
    struct Context {
        var page = ""
        var collection: CollectionRef?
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
            if let action = trailingAction {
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
            SongLikeButton(song: song, context: context)
            Button { presenter.present(.playlist(PlaylistSelection(song: song)), from: host) } label: {
                Label("Choose labels", systemImage: "plus.circle")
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
        Button { presenter.present(.tags(song), from: host) } label: {
            Label("Edit tags", systemImage: "tag")
        }
    }
}

struct SongLikeButton: View {
    @EnvironmentObject private var music: Music
    @EnvironmentObject private var presenter: Presenter
    @Environment(\.presentationHost) private var host
    let song: [String: Any]
    let context: SongMenu.Context

    var body: some View {
        let liked = present(song["starred"]) || context.page == "Liked Songs"
        Button { music.toggleSongLike(song, liked: liked, presenter: presenter, host: host) } label: {
            Label(liked ? "Unlike" : "Like", systemImage: liked ? "heart.slash" : "heart")
        }
    }
}

extension Music {
    /// A library recording already has a home. For a new recording, accept
    /// a label first. Cancelling the picker never leaves an orphan Like.
    func toggleSongLike(_ song: [String: Any], liked: Bool, presenter: Presenter, host: PresentationHost) {
        if isLibrarySong(song) {
            Task { await library(liked ? "unsave" : "save", item: song, kind: "songs") }
        } else {
            presenter.present(.playlist(PlaylistSelection(song: song, likeAfterFiling: true)), from: host)
        }
    }
}
