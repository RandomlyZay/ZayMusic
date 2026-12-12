import SwiftUI

/// Jobs, Imports and YouTube Playlists: the server's work queues, with one action per row.
struct JobsScreen: View {
    @EnvironmentObject private var music: Music
    @StateObject private var catalog: Catalog
    @State private var filter: String
    @State private var connectionWarning = ""
    @State private var visible = false

    init(page: String, filter: String = "all") {
        _catalog = StateObject(wrappedValue: Catalog(page: page))
        _filter = State(initialValue: filter)
    }

    var body: some View {
        List {
            if !connectionWarning.isEmpty && (catalog.error == nil || !catalog.rows.isEmpty) {
                NavigationLink(value: Route.connection) {
                    Label {
                        Text(connectionWarning).multilineTextAlignment(.leading)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    .font(.subheadline)
                }
                .listRowSeparator(.hidden)
                .accessibilityHint("Opens connection settings")
                .accessibilityIdentifier("connection-warning")
            }
            if catalog.page == "Imports", !catalog.rows.isEmpty {
                NavigationLink(value: Route.youtubePlaylists) {
                    Label("Import a YouTube playlist", systemImage: "plus")
                }
            }
            CatalogStatusRows(catalog: catalog)
            if catalog.page == "Jobs" && !catalog.rows.isEmpty {
                JobSummary(rows: catalog.rows, filter: $filter)
            }
            ForEach(visibleRows) { entry in
                AnyView(ManagementRow(item: entry.value, kind: entry.id.kind))
            }
            emptyState
        }
        .listStyle(.plain)
        .navigationTitle(catalog.title)
        .catalogLifecycle(catalog)
        .overlay {
            CatalogPlaceholder(catalog: catalog,
                               connectionWarning: connectionWarning.isEmpty ? nil : connectionWarning)
        }
        .task(id: catalog.accessDenied) {
            connectionWarning = ""
            if catalog.accessDenied { await checkConnection() }
        }
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .task(id: visible) {
            guard visible else { return }
            await pollWhileVisible()
        }
    }

    private var visibleRows: [CatalogRow] {
        let rows = CatalogRow.entries(catalog.rows, kind: catalog.kind)
        guard catalog.page == "Jobs", filter != "all" else { return rows }
        return rows.filter { jobBucket($0.value["status"] as? String ?? "") == filter }
    }

    /// Management pages have no saved copy, so a first load shows a spinner and a failure shows Retry.
    @ViewBuilder private var emptyState: some View {
        if catalog.loaded, !catalog.loading, catalog.error == nil, !catalog.offline {
            if catalog.rows.isEmpty {
                ManagementEmptyRow(page: catalog.page)
            } else if visibleRows.isEmpty, filter != "all" {
                EmptyFilterRow { filter = "all" }
            }
        }
    }

    private func checkConnection() async {
        guard let core = music.core,
              let text = await Task.detached(operation: { try? core.managementStatus() }).value,
              !Task.isCancelled else { return }
        connectionWarning = youtubeAttention(decodeJSON(text)["youtube"] as? [String: Any] ?? [:], accessDenied: catalog.accessDenied)
    }

    /// Every 3 s while something is running, every 20 s otherwise, and only while this page is on screen.
    /// `Catalog.refresh()` drops a call that arrives while one is in flight; that is intended.
    private func pollWhileVisible() async {
        guard catalog.page != "YouTube Playlists" else { return }
        while !Task.isCancelled {
            let seconds: Double = managementIsActive(kind: catalog.kind, rows: catalog.rows) ? 3 : 20
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            await catalog.refresh()
        }
    }
}

private struct JobSummary: View {
    private static let filters: [(value: String, title: String)] = [
        ("active", "In progress"), ("done", "Completed"), ("attention", "Needs attention"),
    ]
    let rows: [[String: Any]]
    @Binding var filter: String

    var body: some View {
        let buckets = rows.map { jobBucket($0["status"] as? String ?? "") }
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Self.filters, id: \.value) { option in
                    let count = buckets.filter { $0 == option.value }.count
                    let selected = filter == option.value
                    FilterChip(title: count > 0 ? "\(option.title) · \(count)" : option.title, selected: selected) {
                        filter = selected ? "all" : option.value
                    }
                    .overlay(alignment: .topTrailing) {
                        if option.value == "attention" && count > 0 && !selected {
                            Circle().fill(.orange).frame(width: 8, height: 8).padding(5)
                                .accessibilityHidden(true)
                        }
                    }
                    .accessibilityIdentifier("job-filter-\(option.value)")
                }
            }
            .padding(.horizontal, 16)
        }
        .listRowSeparator(.hidden)
    }
}

private struct ManagementEmptyRow: View {
    @EnvironmentObject private var router: Router
    let page: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: symbol)
                .font(.headline)
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let action {
                Button(action.title) { router.open(action.route) }
                    .buttonStyle(.bordered)
                    .padding(.vertical, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 24)
        .listRowSeparator(.hidden)
    }

    private var title: String {
        switch page {
        case "Jobs": return "No jobs yet"
        case "Imports": return "No imports yet"
        default: return "No playlists"
        }
    }

    private var detail: String {
        switch page {
        case "Jobs": return "Songs you download or add from YouTube appear here while they work."
        case "Imports": return "Import a YouTube playlist to add its songs to your library."
        default: return "Playlists in your YouTube Music account appear here."
        }
    }

    private var symbol: String {
        switch page {
        case "Jobs": return "arrow.down.app"
        case "Imports": return "square.and.arrow.down"
        default: return "arrow.down.to.line"
        }
    }

    private var action: (title: String, route: Route)? {
        switch page {
        case "Imports": return ("See your YouTube playlists", .youtubePlaylists)
        default: return nil
        }
    }
}

/// A filter can hide every job; keep a way back to the full list.
private struct EmptyFilterRow: View {
    let showAll: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("No jobs match this filter").font(.subheadline).foregroundStyle(.secondary)
            Button("Show all jobs", action: showAll)
                .buttonStyle(.bordered)
                .padding(.vertical, 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .listRowSeparator(.hidden)
    }
}

/// One ZayFetch job, playlist import or YouTube Music playlist, picked by the page's row kind.
struct ManagementRow: View {
    let item: [String: Any]
    let kind: String

    var body: some View {
        switch kind {
        case "jobs": JobRow(item: item)
        case "imports": ImportRow(item: item)
        default: YouTubePlaylistRow(item: item)
        }
    }
}

// MARK: - Jobs

private struct JobRow: View {
    @EnvironmentObject private var music: Music
    let item: [String: Any]
    @State private var pending: String?
    @State private var confirmDismiss = false

    private var id: String { item["id"] as? String ?? "" }
    private var title: String { item["name"] as? String ?? "Download" }
    private var status: String { item["status"] as? String ?? "" }
    private var active: Bool { jobIsActive(status) }
    private var attention: Bool { jobNeedsAttention(status) }
    private var statusText: String {
        jobStatusText(status: status, stage: item["stage"] as? String ?? "", error: item["error"] as? String)
    }
    private var progress: Double? {
        guard let value = item["progress"] as? NSNumber else { return nil }
        return min(1, max(0, value.doubleValue))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: symbol)
                    .font(.body)
                    .foregroundStyle(attention ? Color.orange : Color.secondary)
                    .frame(width: 24, height: 24)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline).lineLimit(2)
                    Text(statusText)
                        .font(.subheadline)
                        .foregroundStyle(attention ? Color.orange : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            if active, let progress, progress > 0 {
                ProgressView(value: progress)
                    .tint(Theme.accent)
                    .accessibilityLabel("Progress")
                    .accessibilityValue("\(Int(progress * 100))%")
            }
            ManagementActionStrip(actions: actions, pending: pending)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("jobs-\(id)")
        .confirmationDialog("Dismiss this job?", isPresented: $confirmDismiss, titleVisibility: .visible) {
            Button("Dismiss job") { perform("deleteJob", success: "Job dismissed.") }
            Button("Keep", role: .cancel) {}
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !active {
                Button("Dismiss") { confirmDismiss = true }
                    .tint(.gray)
            }
        }
    }

    private var symbol: String {
        if active { return "arrow.down.circle" }
        if attention { return "exclamationmark.triangle.fill" }
        if status.lowercased() == "cancelled" { return "xmark.circle" }
        return "checkmark.circle"
    }

    private var actions: [ManagementAction] {
        var actions: [ManagementAction] = []
        if active {
            actions.append(ManagementAction(id: "cancelJob", title: "Cancel") { perform("cancelJob", success: "Cancelled.") })
        } else {
            if attention {
                actions.append(ManagementAction(id: "retryJob", title: "Retry", primary: true) {
                    perform("retryJob", success: "Retrying.")
                })
            }
            actions.append(ManagementAction(id: "dismiss", title: "Dismiss") { confirmDismiss = true })
        }
        return actions
    }

    /// One operation at a time per row: the tapped button spins and nothing else can be tapped.
    private func perform(_ op: String, success: String) {
        guard pending == nil else { return }
        pending = op
        Task {
            let ok = await music.manage(["op": op, "id": id])
            pending = nil
            music.toasts.show(ok ? success : "Action failed. Check the connection and retry.", style: ok ? .success : .error)
        }
    }
}

// MARK: - Imports

private struct ImportRow: View {
    @EnvironmentObject private var music: Music
    @EnvironmentObject private var router: Router
    let item: [String: Any]
    @State private var pending: String?
    @State private var showDetails = false
    @State private var showsJobAfterDetails = false

    private var id: String { item["id"] as? String ?? "" }
    private var title: String { item["name"] as? String ?? "Import" }
    private var playlistId: String? {
        (item["playlistId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }
    private var failed: Int { managementCount(item["failed"]) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                ArtworkView(item: ["id": id, "title": title], kind: .playlist, size: 44)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline).lineLimit(2)
                    Text(importSummary(item))
                        .font(.subheadline)
                        .foregroundStyle(failed > 0 ? Color.orange : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let progress = importProgress(item) {
                        ProgressView(value: progress)
                            .tint(Theme.accent)
                            .accessibilityLabel("Import progress")
                            .accessibilityValue("\(Int(progress * 100))%")
                    }
                }
                Spacer(minLength: 0)
                actionsMenu
            }
            ManagementActionStrip(actions: actions, pending: pending)
            if let pending, pending == "pullImport" || pending == "syncImport" {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(pending == "pullImport" ? "Checking for new songs…" : "Refreshing status…")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("imports-\(id)")
        .sheet(isPresented: $showDetails, onDismiss: {
            if showsJobAfterDetails {
                showsJobAfterDetails = false
                router.open(.jobs(filter: "attention"))
            }
        }) {
            ImportDetailsSheet(importID: id, title: title, initialTracks: item["items"] as? [[String: Any]] ?? []) {
                showsJobAfterDetails = true
                showDetails = false
            }
            .toastOverlay()
        }
    }

    private var actionsMenu: some View {
        Menu {
            Button { perform("pullImport", success: "Checking for new songs.") } label: {
                Label("Check for new songs", systemImage: "arrow.down.circle")
            }
            Button { perform("syncImport", success: "Import refreshed.") } label: {
                Label("Refresh status", systemImage: "arrow.clockwise")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("More import actions")
        .disabled(pending != nil)
    }

    private var actions: [ManagementAction] {
        var actions: [ManagementAction] = []
        if let playlistId {
            actions.append(ManagementAction(id: "open", title: "Open label") {
                router.openCollection("playlists", row: ["id": playlistId, "name": title])
            })
        }
        actions.append(ManagementAction(id: "details", title: "Track details") { showDetails = true })
        if failed > 0 {
            actions.append(ManagementAction(id: "failed", title: "Show failed jobs") {
                router.open(.jobs(filter: "attention"))
            })
        }
        return actions
    }

    private func perform(_ op: String, success: String) {
        guard pending == nil else { return }
        pending = op
        Task {
            let ok = await music.manage(["op": op, "id": id])
            pending = nil
            music.toasts.show(ok ? success : "Action failed. Check the connection and retry.", style: ok ? .success : .error)
        }
    }
}

/// Live track list for one import: failed tracks first, each retryable where the server supports it.
private struct ImportDetailsSheet: View {
    @EnvironmentObject private var music: Music
    @Environment(\.dismiss) private var dismiss
    let importID: String
    let title: String
    let initialTracks: [[String: Any]]
    let openJobs: () -> Void
    @State private var tracks: [[String: Any]]?

    private var live: [[String: Any]] { tracks ?? initialTracks }
    private var sorted: [[String: Any]] { sortedImportTracks(live) }
    private var active: Bool { live.contains { jobIsActive($0["status"] as? String ?? "") } }

    var body: some View {
        NavigationStack {
            List {
                if !live.isEmpty {
                    Text(importSummary(importTotal(live)))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .listRowSeparator(.hidden)
                }
                ForEach(CatalogRow.entries(sorted, kind: "importTracks")) { entry in
                    AnyView(ImportTrackRow(track: entry.value, importID: importID, openJobs: openJobs))
                }
                if live.isEmpty {
                    Text("No songs in this import yet.").foregroundStyle(.secondary)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task { await liveRefreshLoop() }
        }
    }

    /// Counts for the tracks currently shown, so the summary matches the list.
    private func importTotal(_ tracks: [[String: Any]]) -> [String: Any] {
        let statuses = tracks.map { ($0["status"] as? String ?? "").lowercased() }
        return [
            "total": statuses.count,
            "done": statuses.filter { ["done", "complete", "completed"].contains($0) }.count,
            "failed": statuses.filter { ["failed", "error"].contains($0) }.count,
            "pending": statuses.filter { ["pending", "queued", "downloading", "running"].contains($0) }.count,
        ]
    }

    private func liveRefreshLoop() async {
        while !Task.isCancelled {
            await refresh()
            let seconds: Double = active ? 3 : 20
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
        }
    }

    private func refresh() async {
        guard let core = music.core else { return }
        let value = await Task.detached {
            decodeJSON((try? core.browse(page: "Imports", query: "")) ?? "{}")
        }.value
        let imports = value["rows"] as? [[String: Any]] ?? []
        guard let row = imports.first(where: { $0["id"] as? String == importID }),
              let items = row["items"] as? [[String: Any]] else { return }
        tracks = items
    }
}

private struct ImportTrackRow: View {
    @EnvironmentObject private var music: Music
    let track: [String: Any]
    let importID: String
    let openJobs: () -> Void
    @State private var retrying = false

    private var status: String { track["status"] as? String ?? "" }
    private var failed: Bool { ["failed", "error"].contains(status.lowercased()) }
    private var jobId: String? { (track["jobId"] as? String).flatMap { $0.isEmpty ? nil : $0 } }
    private var statusText: String { jobStatusText(status: status, error: track["error"] as? String) }
    private var artist: String { track["artist"] as? String ?? "" }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(track["title"] as? String ?? "Track").lineLimit(2)
                if !artist.isEmpty {
                    Text(artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(failed ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if failed { retryControl }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
    }

    /// The server retries a track's own job, or the whole import when the track has none.
    private var retryControl: some View {
        HStack(spacing: 4) {
            Button {
                retry()
            } label: {
                if retrying {
                    ProgressView().controlSize(.small).padding(.vertical, 5)
                } else {
                    Text("Retry").padding(.vertical, 5).contentShape(Rectangle())
                }
            }
            .buttonStyle(.bordered)
            .disabled(retrying)
            .accessibilityLabel("Retry \(track["title"] as? String ?? "song")")
            .accessibilityValue(retrying ? "In progress" : "")
            if jobId != nil {
                Menu {
                    Button { openJobs() } label: { Label("Show job in Jobs", systemImage: "arrow.up.forward.app") }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("More actions for \(track["title"] as? String ?? "this song")")
            }
        }
    }

    private func retry() {
        guard !retrying else { return }
        retrying = true
        Task {
            let ok: Bool
            if let jobId {
                ok = await music.manage(["op": "retryJob", "id": jobId])
            } else {
                ok = await music.manage(["op": "pullImport", "id": importID])
            }
            retrying = false
            music.toasts.show(ok ? "Retrying." : "Could not retry this song. Check the connection and retry.",
                              style: ok ? .success : .error)
        }
    }
}

// MARK: - YouTube playlists

private struct YouTubePlaylistRow: View {
    @EnvironmentObject private var music: Music
    let item: [String: Any]
    @State private var pending: String?

    private var id: String { item["playlistId"] as? String ?? item["id"] as? String ?? "" }
    private var title: String { item["title"] as? String ?? "YouTube playlist" }
    private var count: Int { managementCount(item["count"]) }
    private var owned: Bool { item["owned"] as? Bool == true }
    private var artwork: [String: Any] { ["id": id, "title": title, "artworkUrl": youtubeArtworkURL(item) ?? ""] }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                ArtworkView(item: artwork, kind: .playlist, size: 48)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline).lineLimit(2)
                    HStack(spacing: 6) {
                        Text(count == 1 ? "1 song" : "\(count) songs")
                            .font(.subheadline).foregroundStyle(.secondary)
                        if owned {
                            Text("Yours")
                                .font(.caption2.bold()).foregroundStyle(.secondary)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 3))
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            ManagementActionStrip(actions: actions, pending: pending)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("youtubePlaylists-\(id)")
    }

    private var actions: [ManagementAction] {
        [ManagementAction(id: "importPlaylist", title: "Import playlist") { start() }]
    }

    private func start() {
        guard pending == nil else { return }
        pending = "importPlaylist"
        Task {
            let ok = await music.manage(["op": "importPlaylist", "id": id])
            pending = nil
            music.toasts.show(ok ? "Import started. Follow it in Imports." : "Import failed. Check the connection and retry.",
                              style: ok ? .success : .error)
        }
    }
}

// MARK: - Shared action row

private struct ManagementAction: Identifiable {
    let id: String
    let title: String
    var primary = false
    let perform: () -> Void
}

/// Buttons under a management row: one row when it fits, a stack at larger text sizes.
private struct ManagementActionStrip: View {
    let actions: [ManagementAction]
    let pending: String?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { buttons }
            VStack(alignment: .leading, spacing: 8) { buttons }
        }
    }

    private var buttons: some View {
        ForEach(actions) { action in button(action) }
    }

    @ViewBuilder private func button(_ action: ManagementAction) -> some View {
        let content = label(action)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .foregroundStyle(action.primary ? Color.black : Color.primary)
        if action.primary {
            Button(action: action.perform) { content }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .disabled(pending != nil)
                .accessibilityLabel(action.title)
                .accessibilityValue(pending == action.id ? "In progress" : "")
        } else {
            Button(action: action.perform) { content }
                .buttonStyle(.bordered)
                .disabled(pending != nil)
                .accessibilityLabel(action.title)
                .accessibilityValue(pending == action.id ? "In progress" : "")
        }
    }

    @ViewBuilder private func label(_ action: ManagementAction) -> some View {
        if pending == action.id {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(action.title)
            }
        } else {
            Text(action.title)
        }
    }
}
