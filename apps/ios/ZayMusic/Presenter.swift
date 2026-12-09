import SwiftUI

enum PresentationHost {
    case tab, player, queue
}

private struct PresentationHostKey: EnvironmentKey {
    static let defaultValue: PresentationHost = .tab
}

extension EnvironmentValues {
    var presentationHost: PresentationHost {
        get { self[PresentationHostKey.self] }
        set { self[PresentationHostKey.self] = newValue }
    }
}

@MainActor final class Presenter: ObservableObject {
    enum Sheet {
        case playlist(PlaylistSelection)
        case tags([String: Any])
    }

    struct PresentedSheet: Identifiable {
        let id = UUID()
        let host: PresentationHost
        let content: Sheet
    }

    enum Confirmation {
        case deletePlaylist(String)
        case deleteSong([String: Any])
    }

    @Published var sheet: PresentedSheet?
    @Published var confirmation: Confirmation?
    @Published var editingPlaylist = false
    @Published var playlistName = ""
    private(set) var playlistID: String?
    private(set) var promptHost: PresentationHost = .tab

    func present(_ sheet: Sheet, from host: PresentationHost) {
        self.sheet = PresentedSheet(host: host, content: sheet)
    }

    func editPlaylist(id: String? = nil, name: String = "", from host: PresentationHost) {
        promptHost = host
        playlistID = id
        playlistName = name
        editingPlaylist = true
    }

    func confirm(_ confirmation: Confirmation, from host: PresentationHost) {
        promptHost = host
        self.confirmation = confirmation
    }
}

private struct AppPresentations: ViewModifier {
    @EnvironmentObject private var music: Music
    @EnvironmentObject private var presenter: Presenter
    let host: PresentationHost

    private var sheet: Binding<Presenter.PresentedSheet?> {
        Binding(get: { presenter.sheet?.host == host ? presenter.sheet : nil },
                set: { if presenter.sheet?.host == host { presenter.sheet = $0 } })
    }

    private func prompt(_ isPresented: @escaping () -> Bool, dismiss: @escaping () -> Void) -> Binding<Bool> {
        Binding(get: { presenter.promptHost == host && isPresented() },
                set: { if !$0, presenter.promptHost == host { dismiss() } })
    }

    private var songToDelete: [String: Any]? {
        if case .deleteSong(let row) = presenter.confirmation { return row }
        return nil
    }

    private var playlistToDelete: String? {
        if case .deletePlaylist(let id) = presenter.confirmation { return id }
        return nil
    }

    func body(content: Content) -> some View {
        content
            .environment(\.presentationHost, host)
            .sheet(item: sheet) { request in
                sheetContent(request.content).toastOverlay()
            }
            .alert(presenter.playlistID == nil ? "New playlist" : "Rename playlist",
                   isPresented: prompt({ presenter.editingPlaylist }, dismiss: { presenter.editingPlaylist = false })) {
                TextField("Playlist name", text: $presenter.playlistName)
                Button("Save") {
                    let id = presenter.playlistID
                    let name = presenter.playlistName
                    Task { await music.mutatePlaylist(["op": id == nil ? "create" : "rename", "id": id ?? "", "name": name]) }
                }
                .disabled(presenter.playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog("Delete playlist?", isPresented: prompt({ playlistToDelete != nil }, dismiss: { presenter.confirmation = nil }),
                                titleVisibility: .visible, presenting: playlistToDelete) { id in
                Button("Delete playlist", role: .destructive) { Task { await music.mutatePlaylist(["op": "delete", "id": id]) } }
            }
            .alert("Delete song from server?", isPresented: prompt({ songToDelete != nil }, dismiss: { presenter.confirmation = nil }),
                   presenting: songToDelete) { row in
                Button("Cancel", role: .cancel) {}
                Button("Delete", role: .destructive) { Task { await music.library("deleteSong", item: row, kind: "songs") } }
            } message: { row in
                Text("“\(rowTitle(row))” is removed from the server library for every device. Offline copies are managed separately.")
            }
    }

    private func sheetContent(_ content: Presenter.Sheet) -> AnyView {
        switch content {
        case .playlist(let selection): return AnyView(PlaylistPickerSheet(selection: selection))
        case .tags(let row): return AnyView(TagEditorSheet(song: row))
        }
    }
}

extension View {
    func appPresentations(_ host: PresentationHost = .tab) -> some View {
        modifier(AppPresentations(host: host))
    }
}
