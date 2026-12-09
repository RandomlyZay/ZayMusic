import SwiftUI

enum AppTab: String, CaseIterable {
    case home, search, library

    var title: String { rawValue.capitalized }
    var symbol: String {
        switch self {
        case .home: return "house.fill"
        case .search: return "magnifyingglass"
        case .library: return "books.vertical"
        }
    }
}

enum Route: Hashable {
    case page(String)
    case collection(CollectionRef)
    case settings
    case jobs(filter: String)
    case imports
    case youtubePlaylists
    case connection
    case connectionAdvanced
}

struct CollectionRef: Hashable {
    let kind: String
    let id: String
    let seed: [String: Any]

    init?(kind: String, row: [String: Any]) {
        guard let id = row["id"] as? String ?? row["value"] as? String, !id.isEmpty else { return nil }
        self.kind = kind
        self.id = id
        var seed: [String: Any] = ["kind": kind, "id": id, "name": rowTitle(row)]
        for key in ["artist", "coverArt", "artworkUrl", "starred"] { seed[key] = row[key] }
        self.seed = seed
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.kind == rhs.kind && lhs.id == rhs.id }

    func hash(into hasher: inout Hasher) {
        hasher.combine(kind)
        hasher.combine(id)
    }
}

@MainActor final class Router: ObservableObject {
    @Published var tab: AppTab = .home
    @Published var homePath: [Route] = []
    @Published var searchPath: [Route] = []
    @Published var libraryPath: [Route] = []
    @Published var showsPlayer = false
    @Published var showsQueue = false
    private var paths: [AppTab: ReferenceWritableKeyPath<Router, [Route]>] {
        [.home: \.homePath, .search: \.searchPath, .library: \.libraryPath]
    }

    func path(for tab: AppTab) -> Binding<[Route]> {
        guard let keyPath = paths[tab] else { preconditionFailure("Missing tab path") }
        return Binding(get: { self[keyPath: keyPath] }, set: { self[keyPath: keyPath] = $0 })
    }

    func open(_ route: Route) {
        showsQueue = false
        showsPlayer = false
        path(for: tab).wrappedValue.append(route)
    }

    func openCollection(_ kind: String, row: [String: Any]) {
        if kind == "liked" { open(.page("Liked Songs")) }
        else if kind == "downloads" { open(.page("Downloads")) }
        else if let collection = CollectionRef(kind: kind, row: row) { open(.collection(collection)) }
    }

    func select(_ tab: AppTab) {
        if self.tab == tab { path(for: tab).wrappedValue.removeAll() }
        else { self.tab = tab }
    }

    func playlistDeleted(_ id: String) {
        for tab in AppTab.allCases {
            let path = path(for: tab)
            if let index = path.wrappedValue.firstIndex(where: {
                guard case .collection(let ref) = $0 else { return false }
                return ref.kind == "playlists" && ref.id == id
            }) {
                path.wrappedValue.removeSubrange(index...)
            }
        }
    }

    /// Another server owns every id, page and download the tabs hold. Screens above Settings and
    /// the other tabs close; the tab the person is on keeps the connection page it is looking at.
    func serverChanged() {
        for tab in AppTab.allCases where tab != self.tab {
            path(for: tab).wrappedValue.removeAll()
        }
        let current = path(for: self.tab)
        var routes = current.wrappedValue
        if let index = routes.lastIndex(where: { route in
            switch route {
            case .settings, .connection, .connectionAdvanced: return true
            default: return false
            }
        }) {
            routes.removeSubrange(routes.index(after: index)...)
        } else {
            routes.removeAll()
        }
        current.wrappedValue = routes
    }
}

@MainActor func routeDestination(_ route: Route) -> AnyView {
    switch route {
    case .page("Liked Songs"): return AnyView(CollectionScreen())
    case .page("Downloads"): return AnyView(DownloadsScreen())
    case .page(let page): return AnyView(CatalogListScreen(page: page))
    case .collection(let ref): return AnyView(CollectionScreen(collection: ref))
    case .settings: return AnyView(SettingsScreen())
    case .jobs(let filter): return AnyView(JobsScreen(page: "Jobs", filter: filter))
    case .imports: return AnyView(JobsScreen(page: "Imports"))
    case .youtubePlaylists: return AnyView(JobsScreen(page: "YouTube Playlists"))
    case .connection: return AnyView(ConnectionScreen())
    case .connectionAdvanced: return AnyView(ConnectionAdvancedScreen())
    }
}

struct TabStack: View {
    @EnvironmentObject private var router: Router
    let tab: AppTab

    private var root: AnyView {
        switch tab {
        case .home: return AnyView(HomeScreen())
        case .search: return AnyView(SearchScreen())
        case .library: return AnyView(LibraryScreen())
        }
    }

    var body: some View {
        NavigationStack(path: router.path(for: tab)) {
            root.navigationDestination(for: Route.self, destination: routeDestination)
        }
        .toastOverlay(active: router.tab == tab && !router.showsPlayer)
        .modifier(LegacyPlayerInset(open: { router.showsPlayer = true }))
    }
}
