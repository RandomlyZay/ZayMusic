import SwiftUI

/// Preferences, downloads and one connection row; the server's plumbing lives behind it.
struct SettingsScreen: View {
    @EnvironmentObject private var music: Music

    var body: some View {
        Form {
            PlaybackSettings()
            DownloadsSettings()
            ImportsSettings()
            ConnectionSettings()
            AboutSettings()
        }
        .navigationTitle("Settings")
        .refreshable { await music.refreshServerStatus() }
        .task { await music.refreshServerStatus() }
    }
}

private struct PlaybackSettings: View {
    @EnvironmentObject private var music: Music

    var body: some View {
        Section {
            Toggle("Autoplay", isOn: Binding(get: { music.autoplay }, set: { music.setAutoplay($0) }))
        } header: {
            Text("Playback")
        } footer: {
            Text("Keep playing similar songs when the queue ends.")
        }
    }
}

private struct DownloadsSettings: View {
    @EnvironmentObject private var music: Music
    @AppStorage(BackgroundDownloads.cellularPreferenceKey) private var cellularDownloads = true

    var body: some View {
        Section {
            Toggle("Download using cellular", isOn: Binding(get: { cellularDownloads }, set: { BackgroundDownloads.cellularAllowed = $0 }))
            LabeledContent("Downloaded audio", value: downloaded)
            NavigationLink(value: Route.page("Downloads")) {
                Label("Manage downloads", systemImage: "arrow.down.circle").foregroundStyle(.primary)
            }
        } header: {
            Text("Downloads")
        } footer: {
            Text("When off, downloads wait for Wi-Fi, including any already running.")
        }
    }

    private var downloaded: String {
        ByteCountFormatter.string(fromByteCount: Int64(music.storageBytes), countStyle: .file)
    }
}

private struct ImportsSettings: View {
    @EnvironmentObject private var music: Music

    var body: some View {
        Section("Downloads & imports") {
            NavigationLink(value: Route.jobs(filter: "all")) {
                Label("Jobs", systemImage: "arrow.down.app.fill").foregroundStyle(.primary)
            }
            .badge(music.attentionCount)
            NavigationLink(value: Route.imports) {
                Label("Imports", systemImage: "square.and.arrow.down.fill").foregroundStyle(.primary)
            }
            NavigationLink(value: Route.youtubePlaylists) {
                Label("YouTube playlists", systemImage: "arrow.down.to.line").foregroundStyle(.primary)
            }
        }
    }
}

private struct ConnectionSettings: View {
    @EnvironmentObject private var music: Music

    var body: some View {
        Section {
            NavigationLink(value: Route.connection) {
                HStack(spacing: 8) {
                    Label("Connection", systemImage: music.serverStatus.attention ? "exclamationmark.triangle" : "network")
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    Text(music.serverStatus.text)
                        .font(.subheadline)
                        .foregroundStyle(music.serverStatus.attention ? .orange : .secondary)
                        .lineLimit(1)
                }
            }
            .accessibilityLabel("Connection")
            .accessibilityIdentifier("connection-status")
            .accessibilityValue(music.serverStatus.text)
        } footer: {
            Text("Server address, YouTube Music sign-in and advanced options.")
        }
    }
}

private struct AboutSettings: View {
    var body: some View {
        Section("About") {
            LabeledContent("Version", value: version)
            LabeledContent("Build", value: build)
                .accessibilityIdentifier("build-commit")
        }
    }

    private var version: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let short = info["CFBundleShortVersionString"] as? String ?? "1.0"
        let number = info["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(number))"
    }

    private var build: String {
        Bundle.main.object(forInfoDictionaryKey: "ZayBuild") as? String ?? "local"
    }
}
