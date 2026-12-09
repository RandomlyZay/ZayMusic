import SwiftUI

struct JobsScreen: View {
    @EnvironmentObject private var music: Music
    @StateObject private var catalog: Catalog
    @State private var filter: String
    @State private var connectionWarning = ""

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
            CatalogStatusRows(catalog: catalog)
            if catalog.page == "Jobs" && !catalog.rows.isEmpty {
                JobSummary(rows: catalog.rows, filter: $filter)
            }
            ForEach(visibleRows) { row in
                AnyView(ManagementRow(item: row.value, kind: catalog.kind))
            }
        }
        .listStyle(.plain)
        .navigationTitle(catalog.title)
        .catalogLifecycle(catalog)
        .overlay { CatalogPlaceholder(catalog: catalog, connectionWarning: connectionWarning.isEmpty ? nil : connectionWarning) }
        .task {
            await checkConnection()
            guard catalog.page != "YouTube Playlists" else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { break }
                await catalog.refresh()
            }
        }
    }

    private var visibleRows: [CatalogRow] {
        let rows = CatalogRow.entries(catalog.rows, kind: catalog.kind)
        guard catalog.page == "Jobs", filter != "all" else { return rows }
        return rows.filter { jobBucket($0.value["status"] as? String ?? "") == filter }
    }

    private func checkConnection() async {
        guard let core = music.core,
              let text = await Task.detached(operation: { try? core.managementStatus() }).value,
              !Task.isCancelled else { return }
        connectionWarning = youtubeAttention(decodeJSON(text)["youtube"] as? [String: Any] ?? [:])
    }
}

private struct JobSummary: View {
    private static let filters = [("active", "In progress"), ("done", "Completed"), ("attention", "Needs attention")]
    let rows: [[String: Any]]
    @Binding var filter: String

    var body: some View {
        let buckets = rows.map { jobBucket($0["status"] as? String ?? "") }
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(Self.filters, id: \.0) { id, title in
                    let count = buckets.filter { $0 == id }.count
                    let selected = filter == id
                    Button { filter = selected ? "all" : id } label: {
                        Text("\(title) · \(count)").font(.subheadline)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .tint(selected ? Theme.accent : (id == "attention" && count > 0 ? .orange : .secondary))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("job-filter-\(id)")
                }
            }
        }
        .scrollIndicators(.hidden)
        .listRowSeparator(.hidden)
    }
}

/// One ZayFetch job, playlist import or YouTube Music playlist with its shared-core actions.
struct ManagementRow: View {
    @EnvironmentObject private var music: Music
    @EnvironmentObject private var router: Router
    let item: [String: Any]
    let kind: String
    @State private var showDetails = false
    @State private var confirmDelete = false
    var id: String { item["id"] as? String ?? item["playlistId"] as? String ?? "" }
    var title: String { item["name"] as? String ?? item["title"] as? String ?? "Download" }
    var status: String { item["status"] as? String ?? "" }
    var active: Bool { ["queued", "running", "downloading"].contains(status) }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            if kind == "jobs" {
                Text([status.capitalized, item["stage"] as? String ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                if active, let progress = item["progress"] as? Double { ProgressView(value: min(1, max(0, progress))).tint(Theme.accent) }
                if let error = item["error"] as? String, !error.isEmpty { Text(error).font(.caption).foregroundStyle(.orange) }
            } else if kind == "imports" {
                Text("\(item["done"] as? Int ?? 0) / \(item["total"] as? Int ?? 0) complete · \(item["failed"] as? Int ?? 0) failed").font(.caption).foregroundStyle(.secondary)
            } else {
                let count = item["count"] as? Int ?? 0
                Text("\(count) song\(count == 1 ? "" : "s")").font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 16) {
                if kind == "jobs" {
                    if ["failed", "cancelled"].contains(status) { Button("Retry") { run("retryJob", success: "Retrying.") } }
                    if active { Button("Cancel") { run("cancelJob", success: "Cancelled.") } }
                    else { Button("Dismiss", role: .destructive) { confirmDelete = true } }
                } else if kind == "imports" {
                    if let playlist = item["playlistId"] as? String, !playlist.isEmpty {
                        Button("Open playlist") { router.openCollection("playlists", row: ["id": playlist, "name": title]) }
                    }
                    Button("Track details") { showDetails = true }
                    if item["failed"] as? Int ?? 0 > 0 { Button("Show failed") { router.open(.jobs(filter: "attention")) }.accessibilityLabel("Show failed jobs") }
                    Menu {
                        Button { run("pullImport", success: "Pulling new songs.") } label: { Label("Pull new songs", systemImage: "arrow.down.circle") }
                        Button { run("syncImport", success: "Import refreshed.") } label: { Label("Refresh status", systemImage: "arrow.clockwise") }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .accessibilityLabel("More import actions")
                } else {
                    Button("Import playlist") { run("importPlaylist", success: "Import started. Track progress in Imports.") }
                }
            }.buttonStyle(.borderless).font(.subheadline)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("\(kind)-\(id)")
        .confirmationDialog("Dismiss this job?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Dismiss job", role: .destructive) { run("deleteJob", success: "Job dismissed.") }
        }
        .sheet(isPresented: $showDetails) {
            ImportDetailsSheet(title: title, tracks: item["items"] as? [[String: Any]] ?? [])
                .toastOverlay()
        }
    }

    func run(_ op: String, success: String) {
        Task {
            let ok = await music.manage(["op": op, "id": id])
            music.toasts.show(ok ? success : "Action failed. Check the connection and retry.", style: ok ? .success : .error)
        }
    }
}

private struct ImportDetailsSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let tracks: [[String: Any]]

    var body: some View {
        NavigationStack {
            List(CatalogRow.entries(tracks)) { entry in
                let track = entry.value
                VStack(alignment: .leading, spacing: 2) {
                    Text(track["title"] as? String ?? "Track")
                    Text([(track["status"] as? String ?? "").capitalized, track["artist"] as? String ?? ""]
                        .filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                    if let error = track["error"] as? String, !error.isEmpty { Text(error).font(.caption).foregroundStyle(.orange) }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
