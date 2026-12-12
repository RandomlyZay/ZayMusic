import SwiftUI

private struct RemovedSong: Decodable, Identifiable {
    let id: String
    let title: String
    let artist: String
    let expires: TimeInterval
}

struct RecentlyDeletedScreen: View {
    @EnvironmentObject private var music: Music
    @State private var songs: [RemovedSong]?
    @State private var busy: String?
    @State private var failed = false

    var body: some View {
        List {
            if failed {
                Button("Couldn’t update Recently Deleted. Retry") { Task { await refresh() } }
            }
            if let songs, !songs.isEmpty {
                Section {
                    ForEach(songs) { song in
                        RemovedSongRow(song: song, busy: busy) { Task { await restore(song) } }
                    }
                } footer: {
                    Text("Songs stay here for 30 days. Restore returns them to Unsorted and syncs them to this iPhone.")
                }
            }
        }
        .overlay {
            if !failed {
                if songs == nil { ProgressView() }
                else if songs?.isEmpty == true {
                    ContentUnavailableView("No deleted songs", systemImage: "trash", description: Text("When a song loses its last label or saved album, you can restore it here for 30 days."))
                }
            }
        }
        .navigationTitle("Recently Deleted")
        .navigationBarTitleDisplayMode(.inline)
        .task { await refresh() }
        .refreshable { await refresh() }
    }

    private struct RecoveryList: Decodable { let songs: [RemovedSong] }

    @MainActor private func refresh() async {
        guard let core = music.core, busy == nil else { return }
        busy = ""
        defer { busy = nil }
        do {
            let rows = try await Task.detached {
                let response = try core.api(service: "fetch", endpoint: "library/trash", method: "GET", parameters: "{}")
                return try JSONDecoder().decode(RecoveryList.self, from: Data(response.utf8)).songs
            }.value
            guard music.core === core else { return }
            songs = rows
            failed = false
        } catch { failed = true }
    }

    @MainActor private func restore(_ song: RemovedSong) async {
        guard let core = music.core, busy == nil else { return }
        busy = song.id
        defer { busy = nil }
        do {
            let params = encodeJSON(["id": song.id])
            _ = try await Task.detached {
                try core.api(service: "fetch", endpoint: "library/restore", method: "POST", parameters: params)
            }.value
            guard music.core === core else { return }
            songs?.removeAll { $0.id == song.id }
            music.savedSongs.restore([song.id])
            failed = false
            music.changes.send(.playlists(id: "", deleted: false))
            music.syncLibrary()
            music.toasts.show("Restored to Unsorted", style: .success)
        } catch { music.toasts.show("Couldn’t restore this song. Try again.", style: .error) }
    }
}

private struct RemovedSongRow: View {
    let song: RemovedSong
    let busy: String?
    let restore: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(song.title).font(.headline)
                Text(song.artist).foregroundStyle(.secondary)
                Text("Expires \(Date(timeIntervalSince1970: song.expires), style: .date)")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if busy == song.id { ProgressView() }
            else {
                Button("Restore", action: restore)
                    .frame(minHeight: 44).buttonStyle(.borderless).disabled(busy != nil)
            }
        }
    }
}
