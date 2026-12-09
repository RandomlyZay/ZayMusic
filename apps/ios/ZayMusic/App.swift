import SwiftUI

@main struct ZayMusicApp: App {
    @UIApplicationDelegateAdaptor(NativeAppDelegate.self) var appDelegate
    @StateObject private var music = Music()
    @StateObject private var router = Router()
    @StateObject private var presenter = Presenter()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(music)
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
    @EnvironmentObject private var music: Music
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
            // Server jobs fail without telling the phone, so look on every return and now and then while open.
            while scenePhase == .active && !Task.isCancelled {
                await music.checkServerAttention()
                do { try await Task.sleep(for: .seconds(300)) } catch { break }
            }
        }
    }
}
