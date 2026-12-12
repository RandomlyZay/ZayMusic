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

    private var playlistToDelete: String? {
        if case .deletePlaylist(let id) = presenter.confirmation { return id }
        return nil
    }

    func body(content: Content) -> some View {
        content
            .environment(\.presentationHost, host)
            .sheet(item: sheet) { request in
                sheetContent(request.content)
            }
            .alert(presenter.playlistID == nil ? "New label" : "Rename label",
                   isPresented: prompt({ presenter.editingPlaylist }, dismiss: { presenter.editingPlaylist = false })) {
                TextField("Label name", text: $presenter.playlistName)
                Button("Save") {
                    let id = presenter.playlistID
                    let name = presenter.playlistName
                    Task { await music.mutatePlaylist(["op": id == nil ? "create" : "rename", "id": id ?? "", "name": name]) }
                }
                .disabled(presenter.playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog("Delete label?", isPresented: prompt({ playlistToDelete != nil }, dismiss: { presenter.confirmation = nil }),
                                titleVisibility: .visible, presenting: playlistToDelete) { id in
                Button("Delete label", role: .destructive) { Task { await music.mutatePlaylist(["op": "delete", "id": id]) } }
            } message: { _ in
                Text("Songs without another label or saved album move to Recently Deleted for 30 days, even if liked.")
            }
    }

    private func sheetContent(_ content: Presenter.Sheet) -> AnyView {
        switch content {
        case .playlist(let selection): return AnyView(PlaylistPickerSheet(selection: selection))
        case .tags(let row): return AnyView(TagEditorSheet(song: row).toastOverlay())
        }
    }
}

extension View {
    func appPresentations(_ host: PresentationHost = .tab) -> some View {
        modifier(AppPresentations(host: host))
    }
}
