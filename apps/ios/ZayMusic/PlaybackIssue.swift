import SwiftUI

/// Search and the full player share the same failure and recovery controls. While
/// browsing alternatives, choosing the recording is always the listener's decision.
struct PlaybackIssue: View {
    @EnvironmentObject private var music: Music
    @State private var showingVersions = false

    var body: some View {
        let song = music.failedSelection ?? music.currentSong
        VStack(alignment: .leading, spacing: 2) {
            Text("\(rowTitle(song)) • \(music.playbackError)")
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("playback-message")
            HStack(spacing: 24) {
                Button("Retry") { music.retryPlayback() }
                    .accessibilityIdentifier("retry-playback")
                    .frame(minWidth: 44, minHeight: 44)
                Button("Other versions") { showingVersions = true }
                    .accessibilityIdentifier("other-versions")
                    .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Theme.accent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .background(Theme.elevated, in: RoundedRectangle(cornerRadius: 12))
        .sheet(isPresented: $showingVersions) { OtherVersions(song: song) }
    }
}

private struct OtherVersions: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var music: Music
    @StateObject private var catalog = Catalog(page: "New music")
    let song: [String: Any]

    private var query: String {
        [rowTitle(song), song["artist"] as? String ?? ""].joined(separator: " ")
    }

    var body: some View {
        let rows = playableRows(catalog.rows).filter { $0["id"] as? String != song["id"] as? String }
        NavigationStack {
            List {
                ForEach(CatalogRow.entries(rows, kind: "songs")) { entry in
                    Button {
                        dismiss()
                        music.playSearchResult(entry.value)
                    } label: { VersionRow(song: entry.value) }
                    .buttonStyle(.plain)
                    .listRowSeparator(.hidden)
                }
            }
            .listStyle(.plain)
            .navigationTitle("Other versions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
            .overlay {
                if catalog.loading || !catalog.loaded { ProgressView() }
                else if rows.isEmpty {
                    ContentUnavailableView {
                        Label(catalog.error == nil ? "No other versions" : "Couldn’t load versions", systemImage: "music.note")
                    } actions: {
                        Button("Retry") { Task { await catalog.refresh() } }
                    }
                }
            }
            .task {
                catalog.connect(to: music)
                await catalog.load(page: "New music", query: query)
            }
        }
    }
}

private struct VersionRow: View {
    let song: [String: Any]

    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(item: song, kind: .song, size: 48)
            VStack(alignment: .leading, spacing: 3) {
                Text(rowTitle(song)).lineLimit(2)
                Text(song["artist"] as? String ?? "").font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if let seconds = song["duration"] as? Double, seconds > 0 {
                Text(clockText(seconds)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }.contentShape(Rectangle())
    }
}
