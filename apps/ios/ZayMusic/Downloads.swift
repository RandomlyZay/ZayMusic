import Foundation
import UIKit
import AVFoundation

let phoneSupportsOpus = AVURLAsset.isPlayableExtendedMIMEType("audio/mp4; codecs=\"opus\"")

func nativeFixtureMode() -> Bool {
    #if DEBUG
    return ProcessInfo.processInfo.arguments.contains("--fixtures") || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    #else
    return false
    #endif
}
extension Notification.Name {
    static let nativeDownloadsChanged = Notification.Name("ZayMusic.downloadsChanged")
    static let nativeSessionDrained = Notification.Name("ZayMusic.sessionDrained")
    static let nativeTransferEnded = Notification.Name("ZayMusic.transferEnded")
}

final class NativeEnvironment {
    static let shared = NativeEnvironment()
    let core: NativeCore?
    let downloads: BackgroundDownloads?
    let server: String
    private(set) var reportServerOverride: String?
    var reportServer: String { reportServerOverride ?? server }

    #if DEBUG
    func setReportServerOverride(_ value: String?) {
        reportServerOverride = value
    }
    #endif

    private init() {
        let server: String
        #if DEBUG
        if nativeFixtureMode() {
            server = ProcessInfo.processInfo.environment["ZAY_FIXTURE_SERVER"].flatMap(validatedServerAddress) ?? "https://example.invalid"
        } else { server = configuredServer() }
        #else
        server = configuredServer()
        #endif
        self.server = server
        let live = try? NativeCore(server: server, directory: nativeServerDirectory(for: server).path)
        core = live
        // Previous builds let a manually entered browser URL override the sign-in destination.
        _ = try? live?.setting(key: "remoteBrowserUrl", value: "null")
        downloads = live.map { BackgroundDownloads(core: $0, server: server) }
    }
}
final class BackgroundSessionEvents: @unchecked Sendable {
    static let shared = BackgroundSessionEvents()
    private let lock = NSLock()
    private var handlers: [String: (id: UUID, handler: () -> Void)] = [:]

    func store(_ identifier: String, handler: @escaping () -> Void) {
        lock.lock()
        let previous = handlers.updateValue((UUID(), handler), forKey: identifier)
        lock.unlock()
        if let previous { DispatchQueue.main.async { previous.handler() } }
    }

    func token(_ identifier: String) -> UUID? {
        lock.lock()
        defer { lock.unlock() }
        return handlers[identifier]?.id
    }

    func complete(_ identifier: String, matching token: UUID? = nil) {
        lock.lock()
        guard token == nil || handlers[identifier]?.id == token else { lock.unlock(); return }
        let handler = handlers.removeValue(forKey: identifier)?.handler
        lock.unlock()
        if let handler { DispatchQueue.main.async { handler() } }
    }
}
final class NativeAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == "io.zaymusic.downloads" else { completionHandler(); return }
        BackgroundSessionEvents.shared.store(identifier, handler: completionHandler)
        if NativeEnvironment.shared.downloads == nil { BackgroundSessionEvents.shared.complete(identifier) }
    }
}

/// Owns the background transfer session. Every OS task carries its core ticket and metadata,
/// so a late callback or a retry can never overwrite a newer record.
final class BackgroundDownloads: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let core: NativeCore
    private let server: String
    private let lock = NSLock()
    private var lastNotification = Date.distantPast
    private let commands = DispatchQueue(label: "io.zaymusic.downloads.commands")
    // Accessed on the commands queue. Jobs wait for restore before using new tickets.
    private var restored = false
    private var transfers: [Int: URLSessionTask] = [:]
    private var waitingToRestore: [() -> Void] = []
    lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: "io.zaymusic.downloads")
        configuration.httpMaximumConnectionsPerHost = 2
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.allowsCellularAccess = true
        configuration.allowsExpensiveNetworkAccess = true
        configuration.allowsConstrainedNetworkAccess = true
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()
    init(core: NativeCore, server: String = defaultServerAddress) {
        self.core = core
        self.server = server
        super.init()
        session.getAllTasks { tasks in
            self.commands.async {
                var active: [[String: Any]] = []
                for task in tasks {
                    let raw = decodeJSON(task.taskDescription ?? "{}")
                    // A prior build may have requested a converted copy or
                    // used a different network policy. Requeue only stale work.
                    let url = task.originalRequest?.url
                    guard task.originalRequest?.allowsCellularAccess != false,
                          raw["cellular"] as? Bool != false, raw["wifiOnly"] as? Bool != true,
                          DownloadTransferPolicy.belongsToServer(url, server: server),
                          let tag = DownloadTransferTag.decode(task.taskDescription),
                          (try? core.downloadActive(id: tag.id, ticket: tag.ticket)) == true,
                          case .keep = DownloadTransferPolicy.restoreDecision(
                              url: url, tag: tag, songSuffix: self.legacySuffix(tag)) else {
                        task.cancel()
                        continue
                    }
                    active.append(["id": tag.id, "ticket": tag.ticket])
                    _ = try? core.beginDownload(id: tag.id, ticket: tag.ticket, taskKey: "ios:\(task.taskIdentifier)")
                    self.track(task)
                }
                try? core.recoverDownloads(activeJson: encodeJSON(active))
                self.restored = true
                let waiting = self.waitingToRestore
                self.waitingToRestore = []
                waiting.forEach { $0() }
                self.changed()
                NotificationCenter.default.post(name: .nativeTransferEnded, object: self)
            }
        }
    }

    // Keep task state changes on the same serial queue as restoration and
    // enqueue. A late callback always uses the latest choice after rapid taps.
    func applyPausePreference() {
        commands.async {
            for task in self.transfers.values { self.applyPreference(to: task) }
        }
    }

    private func track(_ task: URLSessionTask) {
        guard task.state == .running || task.state == .suspended else { return }
        transfers[task.taskIdentifier] = task
        applyPreference(to: task)
    }

    private func applyPreference(to task: URLSessionTask) {
        switch DownloadPause.action(for: task.state, paused: DownloadPause.load()) {
        case .suspend: task.suspend()
        case .resume: task.resume()
        case .none: break
        }
    }

    private func whenRestored(_ operation: @escaping () -> Void) {
        commands.async {
            if self.restored { operation() }
            else { self.waitingToRestore.append(operation) }
        }
    }

    func enqueueMany(_ songs: [[String: Any]]) async -> (started: Int, failed: Int) {
        await withCheckedContinuation { continuation in
            whenRestored {
                var started = 0
                var failed = 0
                for song in songs {
                    guard !DownloadPause.load() else { break }
                    do { if try self.enqueue(song) { started += 1 } }
                    catch { failed += 1 }
                }
                self.changed()
                continuation.resume(returning: (started, failed))
            }
        }
    }

    private func enqueue(_ song: [String: Any]) throws -> Bool {
        let plan = decodeJSON(try core.queueDownload(songJson: encodeJSON(song)))
        if plan["ready"] as? Bool == true || plan["state"] as? String == "downloading" { return false }
        guard let text = plan["url"] as? String, let url = URL(string: text),
              let id = plan["id"] as? String, let ticket = plan["ticket"] as? UInt64 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let task = makeTask(id: id, ticket: ticket, url: url, originalOpus: DownloadTransferPolicy.isOpusSong(song))
        do {
            guard try core.beginDownload(id: id, ticket: ticket, taskKey: "ios:\(task.taskIdentifier)") else {
                task.cancel()
                return false
            }
        } catch {
            task.cancel()
            throw error
        }
        track(task)
        return true
    }

    private func makeTask(id: String, ticket: UInt64, url: URL, originalOpus: Bool) -> URLSessionDownloadTask {
        // Raw Opus downloads stay byte-original; never add an ALAC query to them.
        let requestURL = originalOpus ? url : phoneAudioURL(url, supportsOpus: phoneSupportsOpus)
        var request = URLRequest(url: requestURL)
        request.allowsCellularAccess = true
        request.allowsExpensiveNetworkAccess = true
        request.allowsConstrainedNetworkAccess = true
        request.timeoutInterval = 60
        request.networkServiceType = .background
        let task = session.downloadTask(with: request)
        task.priority = URLSessionTask.lowPriority
        task.taskDescription = DownloadTransferTag.encode(id: id, ticket: ticket, originalOpus: originalOpus)
        return task
    }

    /// Remove only local audio and transfer records. Playlist membership stays intact.
    func remove(_ ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            whenRestored {
                let result = Result {
                    for id in ids { try self.core.deleteDownload(id: id) }
                }
                // Only cancel obsolete tickets. A retry can create a new active task before this callback.
                self.session.getAllTasks { tasks in
                    for task in tasks {
                        let value = decodeJSON(task.taskDescription ?? "{}")
                        if let id = value["id"] as? String, let ticket = value["ticket"] as? UInt64,
                           (try? self.core.downloadActive(id: id, ticket: ticket)) == false { task.cancel() }
                    }
                }
                self.changed()
                continuation.resume(with: result)
            }
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let value = decodeJSON(downloadTask.taskDescription ?? "{}")
        if let id = value["id"] as? String, let ticket = value["ticket"] as? UInt64 {
            try? core.downloadProgress(id: id, ticket: ticket, received: UInt64(max(0, totalBytesWritten)), total: UInt64(max(0, totalBytesExpectedToWrite)))
            changed(force: false)
        }
    }

    /// Only old, untagged tasks need a metadata lookup. The normal path never
    /// serializes the full catalog to start the app or finish a transfer.
    private func legacySuffix(_ tag: DownloadTransferTag) -> String? {
        guard !tag.isCurrent else { return nil }
        for row in decodeRows((try? core.downloads()) ?? "[]") where row["ticket"] as? UInt64 == tag.ticket {
            if let song = row["song"] as? [String: Any], song["id"] as? String == tag.id {
                return song["suffix"] as? String
            }
        }
        return nil
    }

    private static func expectedBytes(_ response: URLResponse?, task: URLSessionTask) -> Int64? {
        guard let response else { return nil }
        let declared = response.expectedContentLength
        if declared > 0 { return declared }
        let counted = task.countOfBytesExpectedToReceive
        if counted > 0 { return counted }
        return declared == 0 ? 0 : nil
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let tag = DownloadTransferTag.decode(downloadTask.taskDescription) else { return }
        let id = tag.id, ticket = tag.ticket
        // A completion can race session restoration or a newer retry. Ignore
        // callbacks whose ticket is no longer the active transfer.
        guard (try? core.downloadActive(id: id, ticket: ticket)) == true else { changed(); return }
        guard DownloadTransferPolicy.belongsToServer(downloadTask.originalRequest?.url, server: server) else {
            try? core.failDownload(id: id, ticket: ticket, reason: "interrupted")
            changed()
            return
        }
        let response = downloadTask.response as? HTTPURLResponse
        let contentType = response?.value(forHTTPHeaderField: "Content-Type") ?? downloadTask.response?.mimeType
        let info = DownloadTransferHTTPResponse(
            statusCode: response?.statusCode, contentType: contentType,
            expectedBytes: Self.expectedBytes(downloadTask.response, task: downloadTask),
            contentRange: response?.value(forHTTPHeaderField: "Content-Range"))
        let attributes = try? FileManager.default.attributesOfItem(atPath: location.path)
        let actualBytes = (attributes?[.size] as? NSNumber)?.int64Value
        switch DownloadTransferPolicy.completionDecision(
            url: downloadTask.originalRequest?.url, tag: tag, songSuffix: legacySuffix(tag),
            response: info, actualBytes: actualBytes) {
        case .complete:
            do { try core.completeDownload(id: id, ticket: ticket, temporaryFile: location.path) }
            catch { try? core.failDownload(id: id, ticket: ticket, reason: "storage") }
        case .fail(let reason):
            try? core.failDownload(id: id, ticket: ticket, reason: reason)
        }
        changed()
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        commands.async { self.transfers[task.taskIdentifier] = nil }
        defer { NotificationCenter.default.post(name: .nativeTransferEnded, object: self) }
        guard let error else { return }
        let value = decodeJSON(task.taskDescription ?? "{}")
        guard let id = value["id"] as? String, let ticket = value["ticket"] as? UInt64 else { return }
        // A transfer cancelled during recovery or a retry is not a
        // failure: its ticket is retired, and the replacement owns the record now.
        if (error as NSError).code == NSURLErrorCancelled { changed(); return }
        guard (try? core.downloadActive(id: id, ticket: ticket)) == true else { changed(); return }
        try? core.failDownload(id: id, ticket: ticket, reason: "transport")
        changed()
    }
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        guard let identifier = session.configuration.identifier,
              let token = BackgroundSessionEvents.shared.token(identifier) else { return }
        // Give the coordinator time to refill the bounded window before iOS suspends
        // the app again. Completion is taken exactly once by BackgroundSessionEvents.
        NotificationCenter.default.post(name: .nativeSessionDrained, object: self, userInfo: ["token": token])
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            BackgroundSessionEvents.shared.complete(identifier, matching: token)
        }
    }
    private func changed(force: Bool = true) {
        lock.lock()
        if !force && Date().timeIntervalSince(lastNotification) < 1.0 { lock.unlock(); return }
        lastNotification = Date(); lock.unlock()
        NotificationCenter.default.post(name: .nativeDownloadsChanged, object: nil)
    }
}
