import Foundation
import UIKit

func nativeFixtureMode() -> Bool {
    ProcessInfo.processInfo.arguments.contains("--fixtures") || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
}
extension Notification.Name {
    static let nativeDownloadsChanged = Notification.Name("ZayMusic.downloadsChanged")
    /// The Wi-Fi-only download preference changed; live transfers adapt before doing more work.
    static let nativeDownloadsCellularChanged = Notification.Name("ZayMusic.downloadsCellularChanged")
}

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

/// Owns the background transfer session. Every OS task carries its core ticket and metadata,
/// so a late callback, a retry or a Wi-Fi-only switch can never overwrite a newer record.
final class BackgroundDownloads: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    /// Whether downloads may use cellular data. Default on, so downloads behave as before.
    static let cellularPreferenceKey = "downloads.cellularAllowed"

    static var cellularAllowed: Bool {
        get { UserDefaults.standard.object(forKey: cellularPreferenceKey) as? Bool ?? true }
        set {
            guard newValue != cellularAllowed else { return }
            UserDefaults.standard.set(newValue, forKey: cellularPreferenceKey)
            NotificationCenter.default.post(name: .nativeDownloadsCellularChanged, object: nil)
        }
    }

    let core: NativeCore
    private let lock = NSLock()
    private var lastNotification = Date.distantPast
    private let commands = DispatchQueue(label: "io.zaymusic.downloads.commands")
    // Accessed on the commands queue. Jobs wait for restore before using new tickets.
    private var restored = false
    private var waitingToRestore: [() -> Void] = []
    /// Songs whose switch-requeue is in flight; a quick second toggle must not requeue them twice.
    private var restarting: Set<String> = []
    /// Songs the cellular switch still intends to restart. An explicit cancel clears the mark.
    private var switching: Set<String> = []
    private var cellularObserver: NSObjectProtocol?
    /// Set while the session is being closed for a server switch; new work must not start then.
    private var closing = false
    private var invalidated: (() -> Void)?
    lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: "io.zaymusic.downloads")
        configuration.httpMaximumConnectionsPerHost = 2
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        // Each request carries the cellular permission. A session that refused cellular would
        // overrule them all, so switching cellular back on would do nothing until a relaunch.
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()
    init(core: NativeCore) {
        self.core = core
        super.init()
        cellularObserver = NotificationCenter.default.addObserver(forName: .nativeDownloadsCellularChanged, object: nil, queue: nil) { [weak self] _ in
            self?.commands.async { self?.reenqueueForCellularChange() }
        }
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
                let waiting = self.waitingToRestore
                self.waitingToRestore = []
                waiting.forEach { $0() }
                self.changed()
            }
            // A preference changed while the app was closed applies to restored transfers too.
            self.commands.async { self.reenqueueForCellularChange() }
        }
    }

    deinit {
        if let cellularObserver { NotificationCenter.default.removeObserver(cellularObserver) }
    }

    private func whenRestored(_ operation: @escaping () -> Void) {
        commands.async {
            if self.restored { operation() }
            else { self.waitingToRestore.append(operation) }
        }
    }

    /// Closes this session for good, so its identifier can be reused for another server. Tasks
    /// still running belong to the server being left, so they are cancelled and not marked failed.
    func shutdown() async {
        beginClosing()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            storeInvalidated { continuation.resume() }
            // Tasks are created on this queue after checking `isClosing`. Closing here means none
            // can be created on a closed session, which raises an exception.
            commands.async { self.session.invalidateAndCancel() }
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
        let task = makeTask(id: id, ticket: ticket, song: song, url: url)
        do {
            guard try core.beginDownload(id: id, ticket: ticket, taskKey: "ios:\(task.taskIdentifier)") else {
                task.cancel()
                return false
            }
        } catch {
            task.cancel()
            throw error
        }
        task.resume()
        return true
    }

    /// Every task records its ticket, its song and the cellular permission it was created with.
    /// A request always carries the current permission; resume data is never reused because it
    /// embeds the old request and would keep (or keep refusing) cellular access.
    private func makeTask(id: String, ticket: UInt64, song: [String: Any], url: URL) -> URLSessionDownloadTask {
        var request = URLRequest(url: url)
        request.allowsCellularAccess = Self.cellularAllowed
        request.timeoutInterval = 60
        let task = session.downloadTask(with: request)
        task.taskDescription = encodeJSON(["id": id, "ticket": ticket, "song": song, "cellular": Self.cellularAllowed])
        return task
    }

    func cancel(_ id: String) async throws {
        try await updateDownloads(ids: [id]) { try self.core.cancelDownload(id: id) }
    }

    func remove(_ id: String) async throws {
        try await updateDownloads(ids: [id]) {
            try self.core.cancelDownload(id: id)
            try self.core.deleteDownload(id: id)
        }
    }

    func removeAll() async throws {
        try await updateDownloads(ids: nil) { try self.core.deleteAllDownloads() }
    }

    private func updateDownloads(ids: [String]?, _ update: @escaping () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            whenRestored {
                guard !self.isClosing else {
                    continuation.resume(throwing: CocoaError(.fileNoSuchFile))
                    return
                }
                let result = Result { try update() }
                if let ids {
                    ids.forEach { self.switching.remove($0); self.restarting.remove($0) }
                } else {
                    self.switching.removeAll()
                    self.restarting.removeAll()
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

    /// Re-queues transfers whose request permission no longer matches the preference.
    /// Each switch cancels the old ticket in the catalog and starts a new task with a new
    /// ticket, so a song can neither be lost nor run twice.
    private func reenqueueForCellularChange() {
        guard !isClosing else { return }
        let target = Self.cellularAllowed
        session.getAllTasks { tasks in
            var pending: [(task: URLSessionDownloadTask, id: String, ticket: UInt64, song: [String: Any])] = []
            for task in tasks {
                guard let download = task as? URLSessionDownloadTask else { continue }
                let value = decodeJSON(download.taskDescription ?? "{}")
                guard let id = value["id"] as? String, let ticket = value["ticket"] as? UInt64 else { continue }
                let permission = value["cellular"] as? Bool ?? true
                guard permission != target, let song = value["song"] as? [String: Any] ?? self.storedSong(id) else { continue }
                pending.append((download, id, ticket, song))
            }
            guard !pending.isEmpty else { return }
            self.commands.async {
                guard !self.isClosing else { return }
                for item in pending {
                    // A cancel may have landed between the snapshot and the serial queue.
                    guard (try? self.core.downloadActive(id: item.id, ticket: item.ticket)) == true else { continue }
                    self.switching.insert(item.id)
                    // Cancel the old transfer, then let `restart` rotate the ticket and build a
                    // request with the new permission. Resume data is not reused: it embeds the
                    // old request, so it could keep using cellular (or keep refusing it).
                    item.task.cancel()
                    self.restart(id: item.id, song: item.song)
                }
            }
        }
    }

    private func storedSong(_ id: String) -> [String: Any]? {
        guard let text = try? core.downloads() else { return nil }
        return decodeRows(text).first { ($0["song"] as? [String: Any])?["id"] as? String == id }?["song"] as? [String: Any]
    }

    /// Runs on the commands queue. The catalog ticket moves first, so the cancelled task's
    /// late `didCompleteWithError` can never mark the fresh record failed.
    private func restart(id: String, song: [String: Any], attempt: Int = 0, tracked: Bool = false) {
        // A cancel or removal that arrived first owns the song now; never restart it.
        guard switching.contains(id), !isClosing else {
            restarting.remove(id)
            return
        }
        if !tracked, !restarting.insert(id).inserted { return }
        guard restored else {
            waitingToRestore.append { [weak self] in
                self?.restart(id: id, song: song, attempt: attempt, tracked: true)
            }
            return
        }
        do {
            try core.cancelDownload(id: id)
            let plan = decodeJSON(try core.queueDownload(songJson: encodeJSON(song)))
            if plan["ready"] as? Bool != true, plan["state"] as? String != "downloading" {
                guard let text = plan["url"] as? String, let url = URL(string: text),
                      let ticket = plan["ticket"] as? UInt64 else { throw CocoaError(.fileReadCorruptFile) }
                let task = makeTask(id: id, ticket: ticket, song: song, url: url)
                guard try core.beginDownload(id: id, ticket: ticket, taskKey: "ios:\(task.taskIdentifier)") else {
                    task.cancel()
                    throw CocoaError(.fileWriteUnknown)
                }
                task.resume()
            }
        } catch {
            // A switch made while the server is unreachable gets a few quiet retries; the
            // record stays put instead of being reported as a failure.
            if attempt < 3 {
                commands.asyncAfter(deadline: .now() + 2) { [weak self] in
                    self?.restart(id: id, song: song, attempt: attempt + 1, tracked: true)
                }
                return
            }
        }
        restarting.remove(id)
        switching.remove(id)
        changed()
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
        guard let error else { return }
        // A server switch cancels its own tasks; that is not a failed download.
        guard !isClosing else { return }
        let value = decodeJSON(task.taskDescription ?? "{}")
        guard let id = value["id"] as? String, let ticket = value["ticket"] as? UInt64 else { return }
        // A transfer we cancelled for a Wi-Fi-only switch, a cancel or a retry is not a
        // failure: its ticket is retired, and the replacement owns the record now.
        if (error as NSError).code == NSURLErrorCancelled { changed(); return }
        guard (try? core.downloadActive(id: id, ticket: ticket)) == true else { changed(); return }
        try? core.failDownload(id: id, ticket: ticket, reason: "transport")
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
