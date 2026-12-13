import SwiftUI

struct SettingsScreen: View {
    var body: some View {
        Form {
            DownloadsSettings()
            AboutSettings()
        }
        .navigationTitle("Settings")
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
