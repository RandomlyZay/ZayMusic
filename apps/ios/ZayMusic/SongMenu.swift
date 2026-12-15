import SwiftUI

/// The trailing swipe on Listen Later already removes the song, so the menu
/// and accessibility actions must not offer that same removal a second time.
let listenLaterRemoveTitle = "Remove from Listen Later"

struct SongMenu: View {
    struct Context {
        var page = ""
        var collection: CollectionRef?
    }

    @Environment(Music.self) private var music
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
            Section { SongLikeButton(song: song, context: context) }
            if context.page != "Listen Later" { SongListenLaterButton(song: song) }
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
            if songRadioRequest(song) != nil {
                Button { music.startSongRadio(song) } label: {
                    Label("Start Radio", systemImage: "dot.radiowaves.left.and.right")
                        .frame(minHeight: 44)
                }
                .accessibilityIdentifier("song-start-radio")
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
    @Environment(Music.self) private var music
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

struct SongListenLaterButton: View {
    @Environment(Music.self) private var music
    let song: [String: Any]

    var body: some View {
        let included = music.listenLater.contains(song)
        if included || music.listenLater.canAdd(song) {
            button(included: included)
        }
    }

    private func button(included: Bool) -> some View {
        Button {
            Task { await music.setListenLater(song, included: !included) }
        } label: {
            Label(included ? listenLaterRemoveTitle : "Add to Listen Later",
                  systemImage: included ? "bookmark.fill" : "bookmark")
        }
        .disabled(music.listenLater.saving)
        .accessibilityIdentifier(included ? "listen-later-remove" : "listen-later-add")
    }
}

extension Music {
    /// A library recording already has a home. For a new recording, accept
    /// a label first. Cancelling the picker never leaves an orphan Like.
    /// Stream-only songs and previews have no saved match, so they take the
    /// picker before Like even when their id does not carry a preview prefix.
    func toggleSongLike(_ song: [String: Any], liked: Bool, presenter: Presenter, host: PresentationHost) {
        if liked {
            Task { await library("unsave", item: song, kind: "songs") }
        } else if let saved = savedSongs.match(song) {
            Task { await library("save", item: saved, kind: "songs") }
        } else {
            presenter.present(.playlist(PlaylistSelection(song: listenLater.canonical(song), likeAfterFiling: true)), from: host)
        }
    }
}
