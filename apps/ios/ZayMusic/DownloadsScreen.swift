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
        // Individual songs play from their rows; there is no play-all row.
        let sorted = arrangeReadyDownloads(groups.ready, query: "", sort: sort)
        let shown = searchDownloadEntries(sorted, query: query)
        List {
            storageSection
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
            DownloadStorageRow(used: music.storageBytes, free: model.freeBytes, loaded: model.loaded)
                .listRowSeparator(.hidden)
                .accessibilityIdentifier("downloads-storage")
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
        // Read failures retry silently in the model; the screen shows no error.
        if groups.isEmpty, model.loading || !model.loaded {
            ProgressView()
        }
    }
}

private struct SyncSummary: View {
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
                // Pause is the only manual download control; syncing and
                // retrying happen automatically in LibrarySync.
                DownloadPauseButton(sync: sync)
            }
            if sync.total > 0 && sync.ready < sync.total {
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
    private var retryTask: Task<Void, Never>?
    private var retryAttempt = 0
    private static var seededFixture = false

    deinit { retryTask?.cancel() }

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

    func refresh() async {
        // A pull-to-refresh is an explicit retry, so it restarts the bound.
        retryTask?.cancel()
        retryTask = nil
        retryAttempt = 0
        await read()
    }

    private func reloadSoon() {
        Task { await read() }
    }

    /// Silent bounded retry of a failed read; no error is shown to the user.
    private func scheduleRetry() {
        guard let delay = DownloadRetryPolicy.delay(afterAttempt: retryAttempt + 1) else { return }
        retryAttempt += 1
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            await self.read()
        }
    }

    private func read() async {
        guard let music else { return }
        guard let core = music.core else {
            error = "Cannot open local catalog."
            loading = false
            loaded = true
            scheduleRetry()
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
            retryAttempt = 0
            retryTask?.cancel()
            retryTask = nil
        } else {
            error = "Could not read downloads."
        }
        freeBytes = free
        reading = false
        loading = false
        loaded = true
        if again { again = false; await read() }
        else if found == nil { scheduleRetry() }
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
