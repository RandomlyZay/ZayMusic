import SwiftUI
import Combine

/// The collection context the queue records when playback starts from Downloads.
let downloadsPlayContext: [String: Any] = ["kind": "downloads", "id": "downloads", "name": "Downloads"]

struct DownloadsScreen: View {
    @EnvironmentObject private var music: Music
    @EnvironmentObject private var router: Router
    @StateObject private var model = DownloadsModel()
    @State private var query = ""
    @AppStorage("downloadsSort") private var sort: DownloadSort = .recent

    private var groups: DownloadGroups { model.groups }

    var body: some View {
        // Play covers everything downloaded; the list below it follows the search.
        let sorted = arrangeReadyDownloads(groups.ready, query: "", sort: sort)
        let shown = searchDownloadEntries(sorted, query: query)
        List {
            storageSection
            noticeSection
            playSection(sorted.map(\.song))
            readySection(shown)
            noMatchesSection(shown)
        }
        .listStyle(.plain)
        .navigationTitle("Downloads")
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search downloads")
        .refreshable { music.syncLibrary(); await model.refresh() }
        .toolbar { toolbarContent }
        .overlay { placeholder }
        .task {
            model.connect(to: music)
            await model.load()
        }
    }

    private var storageSection: some View {
        Section {
            SyncSummary(sync: music.librarySync)
                .listRowSeparator(.hidden)
            DownloadStorageRow(used: music.storageBytes, free: model.freeBytes, loaded: model.loaded && model.error == nil)
                .listRowSeparator(.hidden)
                .accessibilityIdentifier("downloads-storage")
        }
    }

    @ViewBuilder private var noticeSection: some View {
        if let error = model.error, !groups.isEmpty {
            Section {
                Button { Task { await model.refresh() } } label: {
                    Label(error, systemImage: "arrow.clockwise")
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Retries reading downloads")
                .listRowSeparator(.hidden)
            }
        }
    }

    @ViewBuilder private func playSection(_ songs: [[String: Any]]) -> some View {
        if !songs.isEmpty {
            Section {
                DownloadsPlayRow(songs: songs)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 10, trailing: 16))
            }
        }
    }

    @ViewBuilder private func readySection(_ ready: [DownloadEntry]) -> some View {
        if !groups.ready.isEmpty {
            let songs = ready.map(\.song)
            Section {
                ForEach(Array(ready.enumerated()), id: \.element.id) { index, entry in
                    SongRow(song: entry.row, context: SongMenu.Context(page: "Downloads")) {
                        music.playRows(songs, sections: [], at: index, context: downloadsPlayContext)
                    }
                }
            } header: {
                DownloadSectionHeader(title: "Downloaded")
            }
        }
    }

    @ViewBuilder private func noMatchesSection(_ ready: [DownloadEntry]) -> some View {
        if !groups.ready.isEmpty, ready.isEmpty, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Section {
                Text("No downloads match \"\(query)\"")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .listRowSeparator(.hidden)
            }
        }
    }

    @ToolbarContentBuilder private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Picker("Sort", selection: $sort) {
                    ForEach(DownloadSort.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
            } label: {
                Image(systemName: "arrow.up.arrow.down")
            }
            .accessibilityLabel("Sort downloads")
            .accessibilityIdentifier("downloads-sort")
        }
    }

    @ViewBuilder private var placeholder: some View {
        if groups.isEmpty {
            if model.loading || !model.loaded {
                ProgressView()
            } else if let error = model.error {
                ContentUnavailableView {
                    Label("Couldn't read downloads", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Retry") { Task { await model.refresh() } }
                }
            }
        }
    }
}

private struct SyncSummary: View {
    @EnvironmentObject private var music: Music
    @ObservedObject var sync: LibrarySync

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(sync.status).font(.headline)
                    if sync.total > 0 {
                        Text("\(sync.ready) of \(sync.total) songs on this iPhone")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                HStack(spacing: 8) {
                    DownloadPauseButton(sync: sync)
                    if !sync.paused {
                        Button { music.syncLibrary() } label: {
                            Image(systemName: "arrow.clockwise")
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Sync now")
                        .accessibilityIdentifier("downloads-sync")
                    }
                }
            }
            if sync.total > 0 && sync.ready < sync.total {
                ProgressView(value: Double(sync.ready), total: Double(sync.total))
            }
            if sync.needsRetry && !sync.paused {
                Text("Free up space or check your connection, then tap Sync now.")
                    .font(.footnote).foregroundStyle(.secondary)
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

struct DownloadStorageRow: View {
    let used: UInt64
    let free: UInt64
    let loaded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(loaded ? downloadStorageSummary(used: used, free: free) : "Checking storage…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if loaded, used > 0 {
                DownloadCapacityBar(fraction: downloadCapacityFraction(used: used, free: free))
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

/// A thin bar showing how much of the phone's free-plus-downloaded space downloads take.
struct DownloadCapacityBar: View {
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

struct DownloadsPlayRow: View {
    @EnvironmentObject private var music: Music
    let songs: [[String: Any]]

    var body: some View {
        HStack(spacing: 12) {
            Button {
                music.playRows(songs, sections: [songs.indices], at: 0, context: downloadsPlayContext)
            } label: {
                Label("Play", systemImage: "play.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 44)
                    .background(Theme.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Play all downloads")
            .accessibilityIdentifier("downloads-play")

            Button {
                music.shuffle("off", songs: songs, context: downloadsPlayContext)
            } label: {
                Label("Shuffle", systemImage: "shuffle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 44)
                    .background(Theme.elevated, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Shuffle all downloads")
            .accessibilityIdentifier("downloads-shuffle")

            Spacer(minLength: 0)
        }
    }
}

struct DownloadSectionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.title3.bold())
            .foregroundStyle(.primary)
            .textCase(nil)
    }
}

@MainActor final class DownloadsModel: ObservableObject {
    @Published private(set) var groups = DownloadGroups()
    @Published private(set) var loading = false
    @Published private(set) var loaded = false
    @Published private(set) var error: String?
    @Published private(set) var freeBytes: UInt64 = 0
    private weak var music: Music?
    private var observation: AnyCancellable?
    private var reading = false
    private var again = false
    private static var seededFixture = false

    func connect(to music: Music) {
        guard observation == nil else { return }
        self.music = music
        // Rows read their own live progress; the lists change only when a song changes state.
        observation = music.downloadStates.$marks.map { $0.mapValues(\.state) }.removeDuplicates().dropFirst()
            .sink { [weak self] _ in self?.reloadSoon() }
    }

    func load() async {
        guard groups.isEmpty else { return }
        await read()
    }

    func refresh() async { await read() }

    private func reloadSoon() {
        Task { await read() }
    }

    private func read() async {
        guard let music else { return }
        guard let core = music.core else {
            error = "Cannot open local catalog."
            loading = false
            loaded = true
            return
        }
        if reading { again = true; return }
        reading = true
        if groups.isEmpty { loading = true }
        if music.fixture { Self.seedFixture(core) }
        let found = try? await Task.detached { groupDownloads(downloadEntries(decodeRows(try core.downloads()))) }.value
        let free = await Task.detached { Self.freeSpace() }.value
        guard music.core === core else { reading = false; await read(); return }
        if let found {
            groups = found
            error = nil
        } else {
            error = "Could not read downloads."
        }
        freeBytes = free
        reading = false
        loading = false
        loaded = true
        if again { again = false; await read() }
    }

    /// Space the system says apps may use for important data, such as offline playback.
    nonisolated static func freeSpace() -> UInt64 {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let available = values?.volumeAvailableCapacityForImportantUsage, available > 0 else { return 0 }
        return UInt64(available)
    }

    /// The simulator fixture mirrors Catalog's, so screenshots still show a failed download.
    private static func seedFixture(_ core: NativeCore) {
        guard !seededFixture else { return }
        seededFixture = true
        let plan = decodeJSON((try? core.queueDownload(songJson: encodeJSON(["id": "offline-fixture", "title": "Offline fixture", "artist": "ZayMusic"]))) ?? "{}")
        if let ticket = plan["ticket"] as? UInt64 {
            try? core.failDownload(id: "offline-fixture", ticket: ticket, reason: "transport")
        }
    }
}
