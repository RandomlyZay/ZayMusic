import Foundation
import UIKit

func nativeFixtureMode() -> Bool {
    ProcessInfo.processInfo.arguments.contains("--fixtures") || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
}
extension Notification.Name { static let nativeDownloadsChanged = Notification.Name("ZayMusic.downloadsChanged") }

final class NativeEnvironment {
    static let shared = NativeEnvironment()
    /// The live session. Switching servers replaces both together, so the app delegate and Music
    /// never read different cores.
    var core: NativeCore?
    var downloads: BackgroundDownloads?
    private init() {
        let server = nativeFixtureMode() ? (ProcessInfo.processInfo.environment["ZAY_FIXTURE_SERVER"] ?? "https://example.invalid") : configuredServer()
        // Each server owns its own directory; the one in use today keeps the existing directory.
        core = try? NativeCore(server: server, directory: nativeServerDirectory(for: server).path)
        downloads = core.map { BackgroundDownloads(core: $0) }
    }
}
final class BackgroundSessionEvents: @unchecked Sendable {
    static let shared = BackgroundSessionEvents()
    private let lock = NSLock()
    private var handlers: [String: () -> Void] = [:]
    func store(_ identifier: String, handler: @escaping () -> Void) { lock.lock(); handlers[identifier] = handler; lock.unlock() }
    func complete(_ identifier: String) {
        lock.lock(); let handler = handlers.removeValue(forKey: identifier); lock.unlock()
        DispatchQueue.main.async { handler?() }
    }
}
final class NativeAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == "io.zaymusic.downloads" else { completionHandler(); return }
        BackgroundSessionEvents.shared.store(identifier, handler: completionHandler)
        if NativeEnvironment.shared.downloads == nil { BackgroundSessionEvents.shared.complete(identifier) }
    }
}

final class BackgroundDownloads: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let core: NativeCore
    private let lock = NSLock()
    private var lastNotification = Date.distantPast
    private let commands = DispatchQueue(label: "io.zaymusic.downloads.commands")
    // Accessed on the commands queue. Jobs wait for restore before using new tickets.
    private var restored = false
    private var waiting: [() -> Void] = []
    /// Set while the session is being closed for a server switch; new work must not start then.
    private var closing = false
    private var invalidated: (() -> Void)?
    lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: "io.zaymusic.downloads")
        configuration.httpMaximumConnectionsPerHost = 2
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()
    init(core: NativeCore) {
        self.core = core
        super.init()
        session.getAllTasks { tasks in
            var active: [[String: Any]] = []
            for task in tasks {
                let ticket = decodeJSON(task.taskDescription ?? "{}")
                guard let id = ticket["id"] as? String, let generation = ticket["ticket"] as? UInt64,
                      (try? core.downloadActive(id: id, ticket: generation)) == true else { task.cancel(); continue }
                active.append(ticket)
                _ = try? core.beginDownload(id: id, ticket: generation, taskKey: "ios:\(task.taskIdentifier)")
                if task.state == .suspended { task.resume() }
            }
            try? core.recoverDownloads(activeJson: encodeJSON(active))
            self.commands.async {
                self.restored = true
                let waiting = self.waiting
                self.waiting = []
                waiting.forEach { $0() }
                self.changed()
            }
        }
    }

    private func whenRestored(_ operation: @escaping () -> Void) {
        commands.async {
            if self.restored { operation() }
            else { self.waiting.append(operation) }
        }
    }

    /// Closes this session for good, so its identifier can be reused for another server. Tasks
    /// still running belong to the server being left, so they are cancelled and not marked failed.
    func shutdown() async {
        beginClosing()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            storeInvalidated { continuation.resume() }
            session.invalidateAndCancel()
        }
    }

    private func beginClosing() {
        lock.lock()
        closing = true
        lock.unlock()
    }

    private func storeInvalidated(_ done: @escaping () -> Void) {
        lock.lock()
        invalidated = done
        lock.unlock()
    }

    private var isClosing: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closing
    }

    func enqueueMany(_ songs: [[String: Any]]) async -> (started: Int, failed: Int) {
        await withCheckedContinuation { continuation in
            whenRestored {
                var started = 0
                var failed = 0
                for song in songs {
                    do { if try self.enqueue(song) { started += 1 } }
                    catch { failed += 1 }
                }
                self.changed()
                continuation.resume(returning: (started, failed))
            }
        }
    }

    private func enqueue(_ song: [String: Any]) throws -> Bool {
        guard !isClosing else { throw CocoaError(.fileNoSuchFile) }
        let plan = decodeJSON(try core.queueDownload(songJson: encodeJSON(song)))
        if plan["ready"] as? Bool == true || plan["state"] as? String == "downloading" { return false }
        guard let text = plan["url"] as? String, let url = URL(string: text),
              let id = plan["id"] as? String, let ticket = plan["ticket"] as? UInt64 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let task = session.downloadTask(with: url)
        do {
            guard try core.beginDownload(id: id, ticket: ticket, taskKey: "ios:\(task.taskIdentifier)") else {
                task.cancel()
                return false
            }
        } catch {
            task.cancel()
            throw error
        }
        task.taskDescription = encodeJSON(["id": id, "ticket": ticket])
        task.resume()
        return true
    }

    func cancel(_ id: String) async throws {
        try await updateDownloads { try self.core.cancelDownload(id: id) }
    }

    func remove(_ id: String) async throws {
        try await updateDownloads {
            try self.core.cancelDownload(id: id)
            try self.core.deleteDownload(id: id)
        }
    }

    func removeAll() async throws {
        try await updateDownloads { try self.core.deleteAllDownloads() }
    }

    private func updateDownloads(_ update: @escaping () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            whenRestored {
                guard !self.isClosing else {
                    continuation.resume(throwing: CocoaError(.fileNoSuchFile))
                    return
                }
                let result = Result { try update() }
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
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let value = decodeJSON(downloadTask.taskDescription ?? "{}")
        guard let id = value["id"] as? String, let ticket = value["ticket"] as? UInt64 else { return }
        let mime = downloadTask.response?.mimeType ?? ""
        guard let response = downloadTask.response as? HTTPURLResponse, (200...299).contains(response.statusCode), !mime.contains("json"), !mime.contains("text/html") else {
            try? core.failDownload(id: id, ticket: ticket, reason: "http"); changed(); return
        }
        do { try core.completeDownload(id: id, ticket: ticket, temporaryFile: location.path) }
        catch { try? core.failDownload(id: id, ticket: ticket, reason: "storage") }
        changed()
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard error != nil else { return }
        // A server switch cancels its own tasks; that is not a failed download.
        guard !isClosing else { return }
        let value = decodeJSON(task.taskDescription ?? "{}")
        if let id = value["id"] as? String, let ticket = value["ticket"] as? UInt64 {
            try? core.failDownload(id: id, ticket: ticket, reason: "transport")
        }
        changed()
    }
    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        lock.lock()
        let done = invalidated
        invalidated = nil
        lock.unlock()
        done?()
    }
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        if let identifier = session.configuration.identifier { BackgroundSessionEvents.shared.complete(identifier) }
    }
    private func changed(force: Bool = true) {
        lock.lock()
        if !force && Date().timeIntervalSince(lastNotification) < 0.25 { lock.unlock(); return }
        lastNotification = Date(); lock.unlock()
        NotificationCenter.default.post(name: .nativeDownloadsChanged, object: nil)
    }
}
