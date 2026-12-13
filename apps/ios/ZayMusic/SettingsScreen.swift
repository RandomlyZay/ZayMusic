import SwiftUI

/// Preferences, downloads and one connection row; the server's plumbing lives behind it.
struct SettingsScreen: View {
    @EnvironmentObject private var music: Music

    var body: some View {
        Form {
            DownloadsSettings()
            ConnectionSettings()
            AboutSettings()
        }
        .navigationTitle("Settings")
        .refreshable { await music.refreshServerStatus() }
        .task { await music.refreshServerStatus() }
    }
}

private struct DownloadsSettings: View {
    @EnvironmentObject private var music: Music

    var body: some View {
        Section {
            NavigationLink(value: Route.page("Downloads")) {
                LabeledContent {
                    Text(downloaded).foregroundStyle(.secondary)
                } label: {
                    Label("Offline library", systemImage: "arrow.down.circle").foregroundStyle(.primary)
                }
            }.accessibilityLabel("Offline library")
        } header: {
            Text("Offline listening")
        } footer: {
            Text("Saved songs download over Wi-Fi and cellular. Listen Later streams on demand.")
        }
    }

    private var downloaded: String {
        ByteCountFormatter.string(fromByteCount: Int64(music.storageBytes), countStyle: .file)
    }
}

private struct ConnectionSettings: View {
    @EnvironmentObject private var music: Music

    var body: some View {
        Section {
            NavigationLink(value: Route.connection) {
                HStack(spacing: 8) {
                    Label("YouTube Music", systemImage: music.serverStatus.attention ? "exclamationmark.triangle" : "play.rectangle")
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    Text(music.serverStatus.text)
                        .font(.subheadline)
                        .foregroundStyle(music.serverStatus.attention ? .orange : .secondary)
                        .lineLimit(1)
                }
            }
            .accessibilityLabel("YouTube Music")
            .accessibilityIdentifier("connection-status")
            .accessibilityValue(music.serverStatus.text)
        }
    }
}

private struct AboutSettings: View {
    var body: some View {
        Section("About") {
            LabeledContent("Build", value: build)
                .accessibilityIdentifier("build-commit")
        }
    }

    private var build: String {
        Bundle.main.object(forInfoDictionaryKey: "ZayBuild") as? String ?? "local"
    }
}
