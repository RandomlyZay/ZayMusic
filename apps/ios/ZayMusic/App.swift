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
    #if DEBUG
    @State private var reportProofReceiver: ProofReportReceiver?
    #endif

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
        .sheet(isPresented: $router.showsReport) {
            ReportProblemSheet()
        }
        .onReceive(music.changes) { change in
            if case .playlists(let id, true) = change { router.playlistDeleted(id) }
        }
        .task(id: scenePhase == .active) {
            guard scenePhase == .active else { return }
            music.syncLibrary()
        }
        .task { await startDebugReportRouteIfNeeded() }
    }

    private func startDebugReportRouteIfNeeded() async {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--report-sheet") {
            if let note = arguments.first(where: { $0.hasPrefix("--report-note=") }) {
                router.reportPrefillNote = String(note.dropFirst("--report-note=".count))
            }
            router.showsReport = true
        } else if arguments.contains("--report-send-proof") {
            guard let receiver = await ProofReportReceiver.start(),
                  let port = receiver.listeningPort else { return }
            reportProofReceiver = receiver
            NativeEnvironment.shared.setReportServerOverride("http://127.0.0.1:\(port)")
            router.reportPrefillNote = "Playback stopped after switching to headphones."
            router.reportAutoSend = true
            router.showsReport = true
        }
        #endif
    }
}
