import SwiftUI

/// Preferences, downloads and one connection row; the server's plumbing lives behind it.
struct SettingsScreen: View {
    @EnvironmentObject private var music: Music

    var body: some View {
        Form {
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

private struct DownloadsSettings: View {
    @EnvironmentObject private var music: Music
    @AppStorage(BackgroundDownloads.cellularPreferenceKey) private var cellularDownloads = true

    var body: some View {
        Section {
            Toggle("Single saves over cellular", isOn: Binding(get: { cellularDownloads }, set: { BackgroundDownloads.cellularAllowed = $0 }))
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
            Text("Your whole library syncs automatically. The first sync and bulk imports always wait for Wi-Fi.")
        }
    }

    private var downloaded: String {
        ByteCountFormatter.string(fromByteCount: Int64(music.storageBytes), countStyle: .file)
    }
}

private struct ImportsSettings: View {
    @EnvironmentObject private var music: Music

    var body: some View {
        Section("Library") {
            NavigationLink {
                AnyView(RecentlyDeletedScreen())
            } label: {
                Label("Recently Deleted", systemImage: "trash").foregroundStyle(.primary)
            }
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
