import Combine
import Foundation
import Network
import SwiftUI
import UIKit

#if DEBUG
/// Loopback throwaway receiver for the simulator proof route. It accepts the
/// same POST the real server does and answers 201 so a capture can prove the
/// sheet opened, posted once and closed. Never compiled into release builds.
final class ProofReportReceiver: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var continuation: CheckedContinuation<UInt16?, Never>?
    private var completed = false
    private(set) var listeningPort: UInt16?

    static func start() async -> ProofReportReceiver? {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        guard let listener = try? NWListener(using: parameters) else { return nil }
        let receiver = ProofReportReceiver(listener: listener)
        guard let port = await receiver.begin() else { return nil }
        receiver.listeningPort = port
        return receiver
    }

    private init(listener: NWListener) {
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
    }

    private func begin() async -> UInt16? {
        await withCheckedContinuation { continuation in
            lock.lock()
            self.continuation = continuation
            lock.unlock()
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready: self.finish(self.listener.port?.rawValue)
                case .failed: self.finish(nil)
                default: break
                }
            }
            listener.start(queue: DispatchQueue(label: "io.zaymusic.report-proof.listener"))
        }
    }

    private func finish(_ port: UInt16?) {
        lock.lock()
        if completed {
            lock.unlock()
            return
        }
        completed = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: port)
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: DispatchQueue(label: "io.zaymusic.report-proof.connection"))
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            if let headerRange = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let header = String(decoding: buffer[..<headerRange.lowerBound], as: UTF8.self)
                let contentLength = header.split(separator: "\r\n").compactMap { line -> Int? in
                    let parts = line.split(separator: ":", maxSplits: 1)
                    guard parts.count == 2, parts[0].lowercased() == "content-length" else { return nil }
                    return Int(parts[1].trimmingCharacters(in: .whitespaces))
                }.first ?? 0
                let bodyStart = headerRange.upperBound
                if buffer.count - bodyStart >= contentLength {
                    let body = buffer[bodyStart..<(bodyStart + contentLength)]
                    let valid = (try? JSONSerialization.jsonObject(with: Data(body))) is [String: Any]
                    self?.respond(connection,
                                  status: valid ? "201 Created" : "400 Bad Request",
                                  body: valid ? "{\"ok\":true,\"id\":\"proof\"}" : "{\"error\":\"invalid\"}")
                    return
                }
            }
            if isComplete || error != nil {
                connection.cancel()
            } else {
                self?.receive(connection, buffer: buffer)
            }
        }
    }

    private func respond(_ connection: NWConnection, status: String, body: String) {
        let bodyData = Data(body.utf8)
        let head = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + bodyData, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
#endif

enum ReportSender {
    static func post(report: [String: Any], to server: String) async -> Bool {
        guard let url = ReportBuilder.endpointURL(server: server),
              let body = try? ReportBuilder.sendBody(report) else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 30
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return false }
            return (200..<300).contains(http.statusCode)
        } catch {
            return false
        }
    }
}

@MainActor final class ReportSheetModel: ObservableObject {
    private let gate = ReportSendGate()
    @Published private(set) var phase: ReportSendGate.Phase = .idle
    private var sendTask: Task<Void, Never>?

    func send(note: String, build: @escaping @MainActor () -> [String: Any], server: String,
              dismiss: @escaping @MainActor () -> Void) {
        guard gate.begin() else { return }
        phase = .sending
        let report = build()
        sendTask = Task { [weak self] in
            let success = await ReportSender.post(report: report, to: server)
            guard let self, let updated = self.gate.receive(success: success) else { return }
            self.phase = updated
            guard success else { return }
            try? await Task.sleep(for: .milliseconds(650))
            guard !Task.isCancelled, self.gate.phase == .sent else { return }
            dismiss()
        }
    }

    func close() {
        gate.close()
        sendTask?.cancel()
        sendTask = nil
    }
}

struct ReportProblemSheet: View {
    @Environment(Music.self) private var music
    @EnvironmentObject private var router: Router
    @EnvironmentObject private var presenter: Presenter
    @StateObject private var model = ReportSheetModel()
    @State private var note = ""
    @FocusState private var noteFocused: Bool

    private let sentItems = [
        "Screen and open sheets",
        "App build and device details",
        "Current track, queue, labels and search text",
        "Recent errors and requests",
        "Screenshot of this screen",
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("What went wrong?", text: $note, axis: .vertical)
                        .lineLimit(3...8)
                        .focused($noteFocused)
                        .accessibilityIdentifier("report-note")
                }
                Section("What will be sent") {
                    ForEach(sentItems, id: \.self) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: "checkmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            Text(item)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(minHeight: 24)
                    }
                }
                Section {
                    Button(action: send) {
                        HStack(spacing: 8) {
                            Spacer(minLength: 0)
                            if model.phase == .sending { ProgressView() }
                            if model.phase == .sent {
                                Image(systemName: "checkmark")
                            }
                            Text(buttonTitle).fontWeight(.semibold)
                            Spacer(minLength: 0)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(canSend ? Theme.accent : Color.secondary)
                    .disabled(!canSend)
                    .accessibilityLabel(buttonTitle)
                    .accessibilityIdentifier("report-send")
                    if model.phase == .failed {
                        Text("Couldn’t send. Try again.")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("report-error")
                    }
                }
            }
            .navigationTitle("Report a problem")
            .navigationBarTitleDisplayMode(.inline)
        }
        .onAppear {
            if !router.reportPrefillNote.isEmpty { note = router.reportPrefillNote }
        }
        .task {
            #if DEBUG
            guard router.reportAutoSend else { return }
            router.reportAutoSend = false
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            send()
            #endif
        }
        .onDisappear { model.close() }
    }

    private var canSend: Bool { model.phase != .sending && model.phase != .sent }
    private var buttonTitle: String {
        switch model.phase {
        case .sending: return "Sending…"
        case .sent: return "Sent"
        default: return "Send"
        }
    }

    private func send() {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        model.send(note: trimmed,
                   build: { makeReport(note: trimmed) },
                   server: NativeEnvironment.shared.reportServer,
                   dismiss: { router.showsReport = false })
    }

    @MainActor
    private func makeReport(note: String) -> [String: Any] {
        let window = keyWindow()
        let bounds = window?.bounds ?? UIScreen.main.bounds
        let scale = window?.screen.scale ?? UIScreen.main.scale
        let screenshot = window.flatMap(keyWindowPNG)
        let build = appBuildString()
        let device = UIDevice.current
        let platform = "\(device.systemName) \(device.systemVersion) · \(device.model)"
        let userAgent = "ZayMusic/\(build) (\(platform))"
        let requests: [[String: Any]]
        if let core = music.core, let raw = try? core.recentRequests() {
            requests = decodeRows(raw)
        } else {
            requests = []
        }
        return ReportBuilder.makeReport(
            id: UUID().uuidString.lowercased(),
            build: build,
            platform: platform,
            userAgent: userAgent,
            viewport: ["width": Double(bounds.width), "height": Double(bounds.height)],
            devicePixelRatio: Double(scale),
            screen: router.reportScreen(presenter: presenter),
            uiState: reportUIState(),
            note: note,
            errors: ReportLog.shared.snapshot(),
            requests: requests,
            screenshotPNG: screenshot
        )
    }

    private func reportUIState() -> [String: Any] {
        var state: [String: Any] = [
            "current_track": music.currentSong.isEmpty ? NSNull() : music.currentSong,
            "playing": music.playing,
            "buffering": music.buffering,
            "position": music.elapsed,
            "duration": music.duration,
            "shuffle": music.shuffleOn,
            "repeat": music.repeatMode,
            "autoplay": music.autoplay,
            "radio_error": music.radioError,
            "labels": music.librarySync.labels,
            "search_text": router.searchText,
            "library_search_text": router.librarySearchText,
            "downloads": [
                "status": music.librarySync.status,
                "total": music.librarySync.total,
                "ready": music.librarySync.ready,
                "paused": music.librarySync.paused,
            ],
        ]
        if let core = music.core {
            let snapshot = decodeJSON((try? core.queueCommand(command: "{}")) ?? "{}")
            if !snapshot.isEmpty {
                state["queue"] = snapshot["state"] ?? NSNull()
                state["upcoming"] = snapshot["upcoming"] ?? []
                state["queue_context"] = snapshot["context"] ?? [:]
            }
        }
        return state
    }

    private func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap(\.windows)
        return windows.first(where: \.isKeyWindow) ?? windows.first
    }

    private func keyWindowPNG(_ window: UIWindow) -> Data? {
        let bounds = window.bounds
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = window.screen.scale > 0 ? window.screen.scale : 3
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(bounds: bounds, format: format)
        let image = renderer.image { _ in
            window.drawHierarchy(in: bounds, afterScreenUpdates: true)
        }
        return image.pngData()
    }
}
