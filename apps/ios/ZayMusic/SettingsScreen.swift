import SwiftUI

struct SettingsScreen: View {
    @EnvironmentObject private var music: Music

    var body: some View {
        Form {
            Section {
                NavigationLink(value: Route.connection) {
                    Label("Connection", systemImage: "network").foregroundStyle(.primary)
                }
            }
            Section("Playback") {
                Toggle("Autoplay", isOn: Binding(get: { music.autoplay }, set: { music.setAutoplay($0) }))
            }
            Section("Downloads & imports") {
                NavigationLink(value: Route.jobs(filter: "all")) {
                    Label("Jobs", systemImage: "arrow.down.app.fill").foregroundStyle(.primary)
                }
                .badge(music.attentionCount)
                NavigationLink(value: Route.imports) {
                    Label("Imports", systemImage: "square.and.arrow.down.fill").foregroundStyle(.primary)
                }
                NavigationLink(value: Route.youtubePlaylists) {
                    Label("YouTube Playlists", systemImage: "arrow.down.to.line").foregroundStyle(.primary)
                }
            }
            Section("Storage") {
                LabeledContent("Downloaded audio", value: ByteCountFormatter.string(fromByteCount: Int64(music.storageBytes), countStyle: .file))
                NavigationLink(value: Route.page("Downloads")) {
                    Label("Manage downloads", systemImage: "arrow.down.circle").foregroundStyle(.primary)
                }
            }
        }
        .navigationTitle("Settings")
    }
}
