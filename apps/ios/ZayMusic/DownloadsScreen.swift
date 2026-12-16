import SwiftUI

struct DownloadsScreen: View {
    @Environment(Music.self) private var music
    @State private var freeBytes: UInt64?

    var body: some View {
        List {
            SyncSummary(sync: music.librarySync)
                .listRowSeparator(.hidden)
            DownloadStorageRow(used: music.storageBytes, free: freeBytes)
                .listRowSeparator(.hidden)
                .accessibilityIdentifier("downloads-storage")
        }
        .listStyle(.plain)
        .navigationTitle("Downloads")
        .task(id: music.storageBytes) { await refreshStorage() }
        .refreshable {
            music.syncLibrary()
            await refreshStorage()
        }
    }

    private func refreshStorage() async {
        let free = await Task.detached(priority: .utility) { LibrarySync.freeSpace() }.value
        if !Task.isCancelled { freeBytes = free }
    }
}

private struct SyncSummary: View {
    @ObservedObject var sync: LibrarySync

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(sync.status).font(.headline)
                    if let progress = sync.optimization {
                        Text("\(progress.done) of \(progress.total) songs optimized")
                            .font(.subheadline).foregroundStyle(.secondary)
                    } else if sync.total > 0 {
                        Text("\(sync.ready) of \(sync.total) songs on this iPhone")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                // Pause is the only manual download control; syncing and
                // retrying happen automatically in LibrarySync.
                DownloadPauseButton(sync: sync)
            }
            if let progress = sync.optimization {
                ProgressView(value: Double(progress.done), total: Double(progress.total))
            } else if sync.total > 0 && sync.ready < sync.total {
                ProgressView(value: Double(sync.ready), total: Double(sync.total))
            }
        }
    }
}

private struct DownloadPauseButton: View {
    @ObservedObject var sync: LibrarySync

    var body: some View {
        Button { sync.setPaused(!sync.paused) } label: {
            ViewThatFits(in: .horizontal) {
                Label(sync.paused ? "Resume" : "Pause", systemImage: sync.paused ? "play.fill" : "pause.fill")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .background(Theme.elevated, in: Capsule())
                Image(systemName: sync.paused ? "play.fill" : "pause.fill")
                    .frame(width: 44, height: 44)
                    .background(Theme.elevated, in: Capsule())
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(sync.paused ? "Resume downloads" : "Pause downloads")
        .accessibilityHint(sync.paused ? "Resumes all offline downloads" : "Pauses all offline downloads")
        .accessibilityIdentifier(sync.paused ? "downloads-resume" : "downloads-pause")
    }
}

private struct DownloadStorageRow: View {
    let used: UInt64
    let free: UInt64?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(free.map { downloadStorageSummary(used: used, free: $0) } ?? "Checking storage…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let free, used > 0 {
                DownloadCapacityBar(fraction: downloadCapacityFraction(used: used, free: free))
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

/// A thin bar showing how much of the phone's free-plus-downloaded space downloads take.
private struct DownloadCapacityBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.elevated)
                Capsule()
                    .fill(Theme.accent.opacity(0.85))
                    .frame(width: max(0, proxy.size.width * CGFloat(min(max(fraction, 0), 1))))
            }
        }
        .frame(height: 4)
        .accessibilityHidden(true)
    }
}
