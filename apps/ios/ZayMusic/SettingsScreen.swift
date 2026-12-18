import SwiftUI

struct SettingsScreen: View {
    var body: some View {
        Form {
            DownloadsSettings()
            AboutSettings()
            ReportSettings()
        }
        .navigationTitle("Settings")
    }
}

private struct DownloadsSettings: View {
    @Environment(Music.self) private var music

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
            LabeledContent("Build", value: appBuildString())
                .accessibilityIdentifier("build-commit")
        }
    }
}

private struct ReportSettings: View {
    @EnvironmentObject private var router: Router

    var body: some View {
        Section {
            Button { router.showsReport = true } label: {
                HStack(spacing: 12) {
                    Label("Report a problem", systemImage: "exclamationmark.bubble")
                        .foregroundStyle(.primary)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Report a problem")
            .accessibilityIdentifier("report-problem")
        }
    }
}
