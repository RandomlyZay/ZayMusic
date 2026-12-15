import SwiftUI

@main struct ZayMusicApp: App {
    @UIApplicationDelegateAdaptor(NativeAppDelegate.self) var appDelegate
    @State private var music = Music()
    @StateObject private var router = Router()
    @StateObject private var presenter = Presenter()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(music)
                .environmentObject(router)
                .environmentObject(music.toasts)
                .environmentObject(music.downloadStates)
                .environmentObject(presenter)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
        }
    }
}

struct ContentView: View {
    @Environment(Music.self) private var music
    @EnvironmentObject private var router: Router
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TabView(selection: Binding(get: { router.tab }, set: { router.select($0) })) {
            ForEach(AppTab.allCases, id: \.self) { tab in
                AnyView(TabStack(tab: tab))
                    .tabItem { Label(tab.title, systemImage: tab.symbol) }
                    .tag(tab)
            }
        }
        .modifier(SystemTabPlayer(open: { router.showsPlayer = true }))
        .appPresentations()
        .sheet(isPresented: $router.showsPlayer, onDismiss: { router.showsQueue = false }) {
            NowPlayingView()
                .toastOverlay(active: !router.showsQueue)
                .appPresentations(.player)
        }
        .onReceive(music.changes) { change in
            if case .playlists(let id, true) = change { router.playlistDeleted(id) }
        }
        .task(id: scenePhase == .active) {
            guard scenePhase == .active else { return }
            music.syncLibrary()
        }
    }
}
