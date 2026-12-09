import SwiftUI
import Combine
import Network

/// The collection context the queue records when playback starts from Downloads.
let downloadsPlayContext: [String: Any] = ["kind": "downloads", "id": "downloads", "name": "Downloads"]

private func sizeText(_ bytes: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
}

struct DownloadsScreen: View {
    @EnvironmentObject private var music: Music
    @EnvironmentObject private var router: Router
    @StateObject private var model = DownloadsModel()
    @State private var query = ""
    @State private var sort: DownloadSort = .recent
    @State private var confirmingRemoveAll = false

    private var groups: DownloadGroups { groupDownloads(model.entries) }
    private var ready: [DownloadEntry] { arrangeReadyDownloads(groups.ready, query: query, sort: sort) }
    private var readySongs: [[String: Any]] { arrangeReadyDownloads(groups.ready, query: "", sort: sort).map(\.song) }

    var body: some View {
        List {
            storageSection
            noticeSection
            playSection
            downloadingSection
            failedSection
            readySection
            noMatchesSection
        }
        .listStyle(.plain)
        .navigationTitle("Downloads")
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search downloads")
        .refreshable { await model.refresh() }
        .toolbar { toolbarContent }
        .confirmationDialog("Remove all downloads?", isPresented: $confirmingRemoveAll, titleVisibility: .visible) {
            Button("Remove all downloads", role: .destructive) { music.removeAllDownloads() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(music.storageBytes > 0
                 ? "This frees \(sizeText(music.storageBytes)) on this iPhone."
                 : "Every download will be removed from this iPhone.")
        }
        .overlay { placeholder }
        .task {
            model.connect(to: music)
            await model.load()
        }
    }

    private var storageSection: some View {
        Section {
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

    @ViewBuilder private var playSection: some View {
        if !readySongs.isEmpty {
            Section {
                DownloadsPlayRow(songs: readySongs)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 10, trailing: 16))
            }
        }
    }

    @ViewBuilder private var downloadingSection: some View {
        if !groups.active.isEmpty {
            Section {
                ForEach(groups.active, id: \.id) { entry in
                    DownloadingRow(entry: entry, waiting: isWaiting(entry))
                        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                }
            } header: {
                DownloadSectionHeader(title: "Downloading")
            }
        }
    }

    @ViewBuilder private var failedSection: some View {
        if !groups.failed.isEmpty {
            Section {
                ForEach(groups.failed, id: \.id) { entry in
                    FailedDownloadRow(entry: entry)
                        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                }
            } header: {
                FailedDownloadsHeader(songs: groups.failed.map(\.song))
            }
        }
    }

    @ViewBuilder private var readySection: some View {
        if !groups.ready.isEmpty {
            Section {
                ForEach(Array(ready.enumerated()), id: \.element.id) { index, entry in
                    SongRow(song: entry.row, context: SongMenu.Context(page: "Downloads")) {
                        playReady(at: index)
                    }
                }
            } header: {
                DownloadSectionHeader(title: "Downloaded")
            }
        }
    }

    @ViewBuilder private var noMatchesSection: some View {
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
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button(role: .destructive) { confirmingRemoveAll = true } label: {
                    Label("Remove all downloads", systemImage: "trash")
                }
                .disabled(groups.isEmpty)
            } label: {
                Image(systemName: "ellipsis")
            }
            .accessibilityLabel("Download actions")
            .accessibilityIdentifier("downloads-actions")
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
            } else {
                ContentUnavailableView {
                    Label("No downloads yet", systemImage: "arrow.down.circle")
                } description: {
                    Text("Download a playlist or album to play it offline.")
                } actions: {
                    Button("Your Library") { router.select(.library) }
                }
            }
        }
    }

    /// A transfer is waiting when the session says so, or when the Wi-Fi-only preference
    /// meets a cellular or missing connection.
    private func isWaiting(_ entry: DownloadEntry) -> Bool {
        guard entry.active else { return false }
        if model.waitingIDs.contains(entry.id) { return true }
        return downloadWaitsForWiFi(cellularAllowed: model.cellularAllowed,
                                    pathIsCellular: model.pathIsCellular,
                                    pathSatisfied: model.pathSatisfied)
    }

    private func playReady(at index: Int) {
        guard ready.indices.contains(index) else { return }
        music.playRows(ready.map(\.song), sections: [ready.indices], at: index, context: downloadsPlayContext)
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

struct DownloadingRow: View {
    @EnvironmentObject private var music: Music
    @EnvironmentObject private var downloadStates: DownloadStates
    let entry: DownloadEntry
    let waiting: Bool

    private var progress: Double {
        let value = downloadStates.marks[entry.id]?.progress ?? entry.progress
        return value.isFinite ? min(max(value, 0), 1) : 0
    }

    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(item: entry.song, size: 48)
            VStack(alignment: .leading, spacing: 4) {
                Text(rowTitle(entry.song))
                    .lineLimit(1)
                Text(downloadStatusText(progress: progress, waiting: waiting))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                ProgressView(value: progress)
                    .tint(Theme.accent)
            }
            Spacer(minLength: 8)
            Button {
                music.cancelDownload(entry.song)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Cancel download")
            .accessibilityIdentifier("cancel-download-\(entry.id)")
        }
        .contextMenu { SongMenu(song: entry.row, context: SongMenu.Context(page: "Downloads")) }
        .listRowSeparator(.hidden)
        .accessibilityIdentifier("download-active-\(entry.id)")
    }
}

struct FailedDownloadRow: View {
    @EnvironmentObject private var music: Music
    let entry: DownloadEntry

    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(item: entry.song, size: 48)
            VStack(alignment: .leading, spacing: 3) {
                Text(rowTitle(entry.song))
                    .lineLimit(1)
                Text(plainDownloadError(entry.error))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button {
                music.retryDownload(entry.song)
            } label: {
                Text("Retry")
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Retry download")
            .accessibilityIdentifier("retry-download-\(entry.id)")
        }
        .contextMenu { SongMenu(song: entry.row, context: SongMenu.Context(page: "Downloads")) }
        .listRowSeparator(.hidden)
        .accessibilityIdentifier("download-failed-\(entry.id)")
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

struct FailedDownloadsHeader: View {
    @EnvironmentObject private var music: Music
    let songs: [[String: Any]]

    var body: some View {
        HStack {
            Text("Failed")
                .font(.title3.bold())
                .foregroundStyle(.primary)
                .textCase(nil)
            Spacer()
            Button("Retry all") { music.downloadSongs(songs) }
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.borderless)
                .frame(minHeight: 44)
                .accessibilityIdentifier("downloads-retry-all")
        }
    }
}

/// Reads the local download catalog, keeps it live through the app's change events and
/// tracks whether a Wi-Fi-only preference is holding transfers back.
@MainActor final class DownloadsModel: ObservableObject {
    @Published private(set) var entries: [DownloadEntry] = []
    @Published private(set) var loading = false
    @Published private(set) var loaded = false
    @Published private(set) var error: String?
    @Published private(set) var freeBytes: UInt64 = 0
    @Published private(set) var waitingIDs: Set<String> = []
    @Published private(set) var cellularAllowed = BackgroundDownloads.cellularAllowed
    @Published private(set) var pathIsCellular = false
    @Published private(set) var pathSatisfied = true

    private weak var music: Music?
    private var observation: AnyCancellable?
    private var cellularObserver: NSObjectProtocol?
    private var monitor: NWPathMonitor?
    private var reading = false
    private var again = false
    private static var seededFixture = false

    func connect(to music: Music) {
        guard observation == nil else { return }
        self.music = music
        observation = music.changes.sink { [weak self] change in
            guard case .downloads = change else { return }
            self?.reloadSoon()
        }
        cellularObserver = NotificationCenter.default.addObserver(forName: .nativeDownloadsCellularChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.cellularAllowed = BackgroundDownloads.cellularAllowed }
        }
        startMonitor()
    }

    deinit {
        monitor?.cancel()
        if let cellularObserver { NotificationCenter.default.removeObserver(cellularObserver) }
    }

    func load() async {
        guard entries.isEmpty else { return }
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
        if entries.isEmpty { loading = true }
        if music.fixture { Self.seedFixture(core) }
        let text = try? await Task.detached { try core.downloads() }.value
        let free = await Task.detached { Self.freeSpace() }.value
        let marks = music.downloadStates.marks
        let waiting = music.downloads?.waitingSongIDs() ?? []
        if let text {
            entries = downloadEntries(decodeRows(text), marks: marks)
            error = nil
        } else {
            error = "Could not read downloads."
        }
        freeBytes = free
        waitingIDs = waiting
        reading = false
        loading = false
        loaded = true
        if again { again = false; await read() }
    }

    private func startMonitor() {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let cellular = path.usesInterfaceType(.cellular)
            let satisfied = path.status == .satisfied
            Task { @MainActor in
                guard let self else { return }
                if self.pathIsCellular != cellular { self.pathIsCellular = cellular }
                if self.pathSatisfied != satisfied { self.pathSatisfied = satisfied }
            }
        }
        monitor.start(queue: DispatchQueue(label: "io.zaymusic.downloads.network"))
        self.monitor = monitor
    }

    /// Space the system says apps may use for important data, such as offline playback.
    nonisolated private static func freeSpace() -> UInt64 {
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
