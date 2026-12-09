import SwiftUI
import UIKit
import Combine
import AVFoundation
import MediaPlayer

/// MediaPlayer requests artwork off the main thread, so the handler must not be main-actor isolated.
func lockScreenArtwork(_ image: UIImage) -> MPMediaItemArtwork {
    MPMediaItemArtwork(boundsSize: image.size) { _ in image }
}

@MainActor final class Music: ObservableObject {
    @Published var current = "Nothing playing"
    @Published var playing = false
    @Published private(set) var buffering = false
    @Published var autoplay = true
    @Published var currentSong: [String: Any] = [:]
    @Published var shuffleOn = false
    @Published var repeatMode = "off"
    @Published var playbackError = ""
    @Published var radioError = ""
    @Published var attentionCount = 0
    /// The collection the queue was started from; empty for search results and shelves.
    @Published var playContext: [String: Any] = [:]
    @Published var storageBytes: UInt64 = 0
    enum AcquisitionState { case adding, queued }
    @Published private var acquisitions: [String: AcquisitionState] = [:]
    private weak var acquisitionCore: NativeCore?
    let changes = PassthroughSubject<CatalogChange, Never>()
    let toasts: Toasts
    let downloadStates = DownloadStates()
    let artCache = NSCache<NSString, UIImage>()
    var nowPlayingArt: UIImage?
    var wantsPlayback = false
    var resumeAfterRadio = false
    var radioTask: Task<Void, Never>?
    var timeObserver: Any?
    private var playbackStatusObserver: NSKeyValueObservation?
    var playbackEpoch: UInt64 = 0
    var downloadObserver: NSObjectProtocol?
    var player = AVQueuePlayer()
    var core: NativeCore?
    var audioObservers: [NSObjectProtocol] = []
    var resumeAfterInterruption = false
    var observer: NSObjectProtocol?
    var managedItems: Set<ObjectIdentifier> = []
    var itemObservers: [ObjectIdentifier: NSKeyValueObservation] = [:]
    /// The saved position to restore once the rebuilt current item is ready.
    var pendingResume: (item: ObjectIdentifier, position: Double)?
    var downloads: BackgroundDownloads?
    var fixture: Bool { nativeFixtureMode() }
    init(toasts: Toasts? = nil) {
        self.toasts = toasts ?? Toasts()
        core = NativeEnvironment.shared.core
        downloads = NativeEnvironment.shared.downloads
        if let core {
            let snapshot = decodeJSON((try? core.queueCommand(command: "{}")) ?? "{}")
            autoplay = snapshot["autoplay"] as? Bool ?? true
            applyModes(snapshot)
            // Show the restored (paused) track like other music apps; playback still waits for Play.
            if let song = snapshot["current"] as? [String: Any] { currentSong = song; current = song["title"] as? String ?? current }
        }
        downloadObserver = NotificationCenter.default.addObserver(forName: .nativeDownloadsChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.downloadsChanged() }
        }
        observePlaybackClock()
        if let core { Task { await resetSavedVolume(for: core) } }
        // The session is activated when playback starts, so opening the app never stops other audio.
        do { try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default) } catch { self.playbackError = "Audio session unavailable" }
        configureRemoteCommands()
        observeAudioSession()
        observer = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] notification in
            Task { @MainActor in self?.didFinish(notification.object as? AVPlayerItem) }
        }
        audioObservers.append(NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: nil, queue: .main) { [weak self] notification in
            let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor in self?.itemFailed(notification.object as? AVPlayerItem, error: error) }
        })
        observeCore()
        downloadsChanged()
    }
    private func observePlaybackClock() {
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 5, preferredTimescale: 600), queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reportProgress(); self?.savePositionWhilePlaying(); self?.nowPlaying(); self?.requestRadio() }
        }
        playbackStatusObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] observedPlayer, _ in
            Task { @MainActor in
                guard let self, self.player === observedPlayer else { return }
                self.updatePlaybackStatus()
            }
        }
    }
    private func updatePlaybackStatus() {
        let waiting = playing && player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        if buffering != waiting { buffering = waiting }
        nowPlaying()
    }
    func resetSavedVolume(for core: NativeCore) async {
        let snapshot = await Task.detached(priority: .utility) {
            guard core.volume() != 1 else { return [String: Any]() }
            do {
                try core.setVolume(volume: 1)
                return decodeJSON(try core.queueCommand(command: "{}"))
            } catch { return [:] }
        }.value
        guard self.core === core, (snapshot["playbackEpoch"] as? NSNumber)?.uint64Value == playbackEpoch,
              let gain = (snapshot["gain"] as? NSNumber)?.floatValue else { return }
        player.volume = gain
    }
    private func configureRemoteCommands() {
        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.addTarget { [weak self] _ in Task { @MainActor in self?.resume() }; return .success }
        commands.pauseCommand.addTarget { [weak self] _ in Task { @MainActor in self?.pause() }; return .success }
        commands.togglePlayPauseCommand.addTarget { [weak self] _ in Task { @MainActor in self?.togglePlayback() }; return .success }
        commands.stopCommand.addTarget { [weak self] _ in Task { @MainActor in self?.pause(); self?.seek(to: 0) }; return .success }
        commands.nextTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.advance() }; return .success }
        commands.previousTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.previous() }; return .success }
        commands.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = event.positionTime
            Task { @MainActor in self?.seek(to: position) }
            return .success
        }
    }
    private func observeAudioSession() {
        let center = NotificationCenter.default
        audioObservers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let raw = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue ?? 0
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
            Task { @MainActor in self?.interruption(began: type == .began, shouldResume: shouldResume) }
        })
        audioObservers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            // Unplugging headphones or losing a Bluetooth/CarPlay output pauses, as in every iOS music app.
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue
            guard reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
            Task { @MainActor in self?.pause() }
        })
        audioObservers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.mediaServicesReset() }
        })
    }
    /// Calls, alarms and Siri pause playback; it resumes only when we were playing and iOS allows it.
    func interruption(began: Bool, shouldResume: Bool) {
        if began {
            // A suspended app can receive a stale "began" after waking; ignore it when idle.
            guard playing || wantsPlayback else { return }
            resumeAfterInterruption = wantsPlayback
            reportProgress()
            savePosition()
            player.pause(); playing = false; updatePlaybackStatus()
        } else {
            let restart = resumeAfterInterruption && shouldResume
            resumeAfterInterruption = false
            if restart { resume() } else if !playing { wantsPlayback = false; updatePlaybackStatus() }
        }
    }
    /// The rebuilt item resumes from the saved position, so recovery never restarts the song.
    func mediaServicesReset() {
        savePosition()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        playbackStatusObserver?.invalidate()
        player.pause()
        forgetItems()
        player.removeAllItems()
        // Objects created before a media-server reset are invalid; recreate the native player.
        player = AVQueuePlayer()
        observePlaybackClock()
        playing = false
        wantsPlayback = false
        resumeAfterInterruption = false
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        rebuild(start: false)
    }
    func command(_ value: [String: Any]) -> [String: Any] {
        guard let core else { toasts.show("Cannot open local catalog.", style: .error); return [:] }
        do {
            let result = decodeJSON(try core.queueCommand(command: encodeJSON(value)))
            applyModes(result)
            if let op = value["op"] as? String, ["shuffle", "repeat", "playNext", "playLast", "append", "remove", "move", "removeSecondary", "moveSecondary", "moveUpcoming", "moveItem", "clearSecondary", "clearMain", "restore"].contains(op) {
                refreshUpcoming()
            }
            return result
        } catch {
            toasts.show("Queue could not be updated.", style: .error)
            return [:]
        }
    }
    func applyModes(_ snapshot: [String: Any]) {
        playbackEpoch = (snapshot["playbackEpoch"] as? NSNumber)?.uint64Value ?? 0
        let radio = snapshot["radioError"] as? String ?? ""
        if radio != radioError { radioError = radio }
        guard let state = snapshot["state"] as? [String: Any] else { return }
        let context = snapshot["context"] as? [String: Any] ?? [:]
        if !(context as NSDictionary).isEqual(to: playContext) { playContext = context }
        let shuffle = state["shuffle"] as? Bool ?? false
        let repeatValue = state["repeat"] as? String ?? "off"
        if shuffle != shuffleOn { shuffleOn = shuffle }
        if repeatValue != repeatMode { repeatMode = repeatValue }
    }
    var elapsed: Double { let time = player.currentTime().seconds; return time.isFinite ? max(0, time) : 0 }
    var duration: Double {
        let time = player.currentItem?.duration.seconds ?? .nan
        return time.isFinite && time > 0 ? time : (currentSong["duration"] as? Double ?? 0)
    }
    var progressFraction: Double { duration > 0 ? min(1, elapsed / duration) : 0 }
    func seek(to seconds: Double) {
        player.seek(to: CMTime(seconds: max(0, seconds), preferredTimescale: 600))
        savePosition(max(0, seconds))
        nowPlaying()
    }
    /// The core ignores reports from an older epoch or song, so late clocks never overwrite a newer track.
    func savePosition(_ position: Double? = nil) {
        guard let core, let id = currentSong["id"] as? String, player.currentItem != nil else { return }
        try? core.savePlaybackPosition(epoch: playbackEpoch, songId: id, position: position ?? elapsed)
    }
    func savePositionWhilePlaying() {
        guard playing, player.timeControlStatus == .playing, player.rate > 0 else { return }
        savePosition()
    }
    /// Cover art through the shared core cache; nil means "keep the placeholder".
    func artwork(_ item: [String: Any], size: Int) async -> UIImage? {
        let source = [item["artworkUrl"], item["coverArt"], item["albumId"]].compactMap { $0 as? String }.filter { !$0.isEmpty }
        guard let core, !source.isEmpty else { return nil }
        let key = "\(size)|\(source.joined(separator: "|"))" as NSString
        if let cached = artCache.object(forKey: key) { return cached }
        let json = encodeJSON(item)
        let data = await Task.detached(priority: .utility) { try? core.artwork(itemJson: json, size: UInt32(size)) }.value
        guard let data, let image = UIImage(data: data) else { return nil }
        artCache.setObject(image, forKey: key)
        return image
    }
    func setCurrent(_ song: [String: Any]?) {
        currentSong = song ?? [:]
        current = song?["title"] as? String ?? "Nothing playing"
        nowPlayingArt = nil
        guard let song else { return }
        Task {
            let image = await self.artwork(song, size: 600)
            guard self.currentSong["id"] as? String == song["id"] as? String else { return }
            self.nowPlayingArt = image
            self.nowPlaying()
        }
    }
    /// A row supplies its own section and collection so the queue never depends on the visible tab.
    func playRows(_ rows: [[String: Any]], sections: [Range<Int>], at index: Int, context: [String: Any]) {
        guard let selection = playbackContext(rows, sections: sections, selected: index), let core else { return }
        do {
            applyModes(decodeJSON(try core.playRows(songsJson: encodeJSON(selection.songs),
                                                  index: UInt32(selection.index), contextJson: encodeJSON(context))))
            if !context.isEmpty { changes.send(.recentContexts) }
            rebuild()
        } catch { reportPlaybackFailure("Could not start playback.") }
    }

    func jumpToQueueRow(_ row: [String: Any]) {
        guard let lane = row["queueLane"] as? String, let index = row["queueIndex"] as? Int else { return }
        guard !command(["op": lane == "priority" ? "jumpSecondary" : "jump", "index": index]).isEmpty else { return }
        rebuild()
    }

    /// The playing song as a song row, whatever kind of page the tab underneath shows.
    var currentSongRow: [String: Any] { var song = currentSong; if !song.isEmpty { song["browseKind"] = "songs" }; return song }
    /// Collection Play: playlists and Liked Songs start shuffled at a random song; albums start in order.
    func playCollection(_ songs: [[String: Any]], context: [String: Any]) {
        guard let core, !songs.isEmpty else { return }
        let songsJson = encodeJSON(songs)
        let contextJson = encodeJSON(context)
        wantsPlayback = true
        Task {
            do {
                let snapshot = decodeJSON(try await Task.detached { try core.playCollection(songsJson: songsJson, contextJson: contextJson) }.value)
                self.applyModes(snapshot)
                self.changes.send(.recentContexts)
                self.rebuild(start: true)
            } catch { self.reportPlaybackFailure("Could not start playback.") }
        }
    }
    /// Plays a Home shortcut without opening it; the core loads the collection's songs.
    func playShortcut(_ item: [String: Any]) {
        guard let core else { return }
        let contextJson = encodeJSON(item)
        wantsPlayback = true
        playbackError = ""
        Task {
            do {
                let snapshot = decodeJSON(try await Task.detached { try core.playContext(contextJson: contextJson) }.value)
                self.applyModes(snapshot)
                self.changes.send(.recentContexts)
                self.rebuild(start: true)
            } catch { self.wantsPlayback = false; self.reportPlaybackFailure("Could not play \(rowTitle(item)). Check the connection and retry.") }
        }
    }
    func requestRadio() {
        guard !fixture, wantsPlayback, radioTask == nil, let core else { return }
        radioTask = Task {
            let extended = await Task.detached { (try? core.ensureRadio()) ?? false }.value
            self.radioTask = nil
            // Surface the core's radio error (or clear it) without changing the queue.
            self.applyModes(decodeJSON((try? core.queueCommand(command: "{}")) ?? "{}"))
            guard self.wantsPlayback else { return }
            if self.resumeAfterRadio && extended {
                self.resumeAfterRadio = false
                if self.command(["op": "next"])["continue"] as? Bool == true { self.rebuild() }
            } else if extended { self.topUpUpcoming() }
        }
    }
    func setAutoplay(_ enabled: Bool) {
        do {
            guard let core else { throw CocoaError(.fileNoSuchFile) }
            try core.setAutoplay(enabled: enabled)
            autoplay = enabled
            if enabled { requestRadio() }
        } catch { toasts.show("Autoplay could not be updated.", style: .error) }
    }
    func topUpUpcoming() {
        guard let core, player.currentItem != nil else { return }
        let snapshot = decodeJSON((try? core.queueCommand(command: "{}")) ?? "{}")
        let existing = max(0, player.items().count - 1)
        for next in (snapshot["upcoming"] as? [[String: Any]] ?? []).prefix(2).dropFirst(existing) {
            if let text = try? core.mediaUrl(songJson: encodeJSON(next), download: false), let url = URL(string: text) {
                player.insert(makeItem(url), after: player.items().last)
            }
        }
        Task.detached { try? core.warmUpcoming() }
    }
    func shuffle(_ density: String, songs: [[String: Any]], context: [String: Any]) {
        guard let core, !songs.isEmpty else { return }
        let source = encodeJSON(songs)
        let contextJson = context.isEmpty ? nil : encodeJSON(context)
        wantsPlayback = true
        Task {
            do {
                let result = decodeJSON(try await Task.detached { try core.startShuffleIn(songsJson: source, density: density, contextJson: contextJson) }.value)
                if contextJson != nil { self.changes.send(.recentContexts) }
                let snapshot = decodeJSON(try core.queueCommand(command: "{}"))
                if result["applied"] as? Bool == true, result["generation"] as? UInt64 == snapshot["generation"] as? UInt64 {
                    if let warning = result["warning"] as? String, !warning.isEmpty { toasts.show(warning, style: .info) }
                    self.rebuild(start: self.wantsPlayback)
                }
            } catch { self.reportPlaybackFailure("Could not prepare shuffle.") }
        }
    }
    /// Edits one queue lane without changing the screen underneath.
    func queueAction(_ operation: String, row: [String: Any], delta: Int = 0) {
        guard let lane = row["queueLane"] as? String, let index = row["queueIndex"] as? Int else { return }
        let value: [String: Any]
        switch (operation, lane == "priority") {
        case ("remove", true): value = ["op": "removeSecondary", "index": index]
        case ("remove", false): value = ["op": "remove", "index": index]
        case ("move", true): value = ["op": "moveSecondary", "from": index, "to": max(0, index + delta)]
        case ("move", false): value = ["op": "moveUpcoming", "from": index, "direction": delta]
        default: return
        }
        let before = (command([:])["current"] as? [String: Any])?["id"] as? String
        let snapshot = command(value)
        guard !snapshot.isEmpty else { return }
        let after = (snapshot["current"] as? [String: Any])?["id"] as? String
        if before != after { rebuild(start: wantsPlayback) }
    }
    func refreshUpcoming() {
        guard let core, let currentItem = player.currentItem else { return }
        for item in player.items() where item !== currentItem { player.remove(item) }
        forgetItems(except: currentItem)
        let snapshot = decodeJSON((try? core.queueCommand(command: "{}")) ?? "{}")
        for next in (snapshot["upcoming"] as? [[String: Any]] ?? []).prefix(2) {
            if let text = try? core.mediaUrl(songJson: encodeJSON(next), download: false), let url = URL(string: text) {
                player.insert(makeItem(url), after: player.items().last)
            }
        }
        Task.detached { try? core.warmUpcoming() }
    }
    /// Every queued AVPlayerItem is tracked so stale end and failure events are ignored.
    func makeItem(_ url: URL) -> AVPlayerItem {
        let item = AVPlayerItem(url: url)
        let key = ObjectIdentifier(item)
        managedItems.insert(key)
        itemObservers[key] = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            let status = item.status
            let error = item.error
            Task { @MainActor in
                if status == .failed { self?.itemFailed(item, error: error) } else if status == .readyToPlay { self?.itemReady(item) }
            }
        }
        return item
    }
    func forgetItems(except kept: AVPlayerItem? = nil) {
        let key = kept.map { ObjectIdentifier($0) }
        for (id, observation) in itemObservers where id != key { observation.invalidate(); itemObservers[id] = nil }
        managedItems = key.map { Set([$0]) } ?? []
        if pendingResume?.item != key { pendingResume = nil }
    }
    func itemReady(_ item: AVPlayerItem) {
        guard let pending = pendingResume, pending.item == ObjectIdentifier(item), player.currentItem === item else { return }
        pendingResume = nil
        if elapsed < pending.position - 1 { player.seek(to: CMTime(seconds: pending.position, preferredTimescale: 600)) }
    }
    /// A failed item never leaves the UI claiming to play. Broken preloads are dropped and
    /// rebuilt when the queue reaches them.
    func itemFailed(_ item: AVPlayerItem?, error: Error?) {
        guard let item, managedItems.contains(ObjectIdentifier(item)) else { return }
        guard player.currentItem === item else {
            player.remove(item)
            managedItems.remove(ObjectIdentifier(item)); itemObservers.removeValue(forKey: ObjectIdentifier(item))?.invalidate()
            return
        }
        let local = (item.asset as? AVURLAsset)?.url.isFileURL ?? false
        let preview = (currentSong["id"] as? String)?.hasPrefix("yt:") == true
        player.pause()
        playing = false; wantsPlayback = false; resumeAfterRadio = false
        playbackError = playbackFailureMessage(error, preview: preview, local: local)
        updatePlaybackStatus()
    }
    func rebuild(start: Bool = true) {
        wantsPlayback = start
        resumeAfterRadio = false
        playbackError = ""
        player.pause(); forgetItems(); player.removeAllItems()
        guard let core else {
            playing = false
            wantsPlayback = false
            setCurrent(nil)
            updatePlaybackStatus()
            return
        }
        let snapshot = command([:])
        guard let song = snapshot["current"] as? [String: Any] else { playing = false; wantsPlayback = false; setCurrent(nil); updatePlaybackStatus(); return }
        do {
            let url = try core.mediaUrl(songJson: encodeJSON(song), download: false)
            guard let url = URL(string: url) else { throw CocoaError(.fileReadInvalidFileName) }
            let item = makeItem(url)
            player.insert(item, after: nil)
            setCurrent(song)
            // Launch, recovery and rebuilt queues continue from the core's saved position.
            let resumeAt = (snapshot["resumePosition"] as? NSNumber)?.doubleValue ?? 0
            if resumeAt > 0 {
                pendingResume = (ObjectIdentifier(item), resumeAt)
                player.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600))
            }
            // Prime the actual next queue item so AVFoundation can transition while suspended.
            let upcoming = snapshot["upcoming"] as? [[String: Any]] ?? []
            for next in upcoming.prefix(2) {
                if let nextURL = URL(string: try core.mediaUrl(songJson: encodeJSON(next), download: false)) { player.insert(makeItem(nextURL), after: player.items().last) }
            }
            player.volume = (snapshot["gain"] as? NSNumber)?.floatValue ?? 1
            Task.detached { try? core.warmUpcoming() }
            if start { resume() } else { playing = false; updatePlaybackStatus() }
        } catch {
            playing = false; wantsPlayback = false
            if player.currentItem == nil { setCurrent(song) }
            playbackError = (song["id"] as? String)?.hasPrefix("yt:") == true ? "This preview can't be played right now." : "This song can't be played right now. Check the connection and retry."
            updatePlaybackStatus()
        }
    }
    func didFinish(_ item: AVPlayerItem?) {
        guard let item, managedItems.remove(ObjectIdentifier(item)) != nil else { return }
        itemObservers.removeValue(forKey: ObjectIdentifier(item))?.invalidate()
        let completedDuration = item.duration.seconds
        let end = completedDuration.isFinite && completedDuration > 0 ? completedDuration : (currentSong["duration"] as? Double ?? 0)
        reportProgress(position: end, duration: end, finished: true)
        let advanced = command(["op": "next"])
        if advanced["continue"] as? Bool != true {
            playing = false; resumeAfterRadio = wantsPlayback; updatePlaybackStatus(); requestRadio(); return
        }
        // A dropped preload leaves AVFoundation without a next item; rebuild from the core.
        if player.currentItem == nil { rebuild(start: wantsPlayback); return }
        let snapshot = command([:])
        if let song = snapshot["current"] as? [String: Any] { setCurrent(song) }
        player.volume = (snapshot["gain"] as? NSNumber)?.floatValue ?? 1
        if let core, let upcoming = snapshot["upcoming"] as? [[String: Any]], upcoming.count > 1,
           let text = try? core.mediaUrl(songJson: encodeJSON(upcoming[1]), download: false), let url = URL(string: text) {
            player.insert(makeItem(url), after: player.items().last)
        }
        updatePlaybackStatus()
        requestRadio()
    }
    func resume() {
        if player.currentItem == nil || player.currentItem?.status == .failed { rebuild(); return }
        try? AVAudioSession.sharedInstance().setActive(true)
        playbackError = ""
        playing = true
        wantsPlayback = true
        player.play()
        updatePlaybackStatus()
        requestRadio()
    }
    func pause() {
        savePosition()
        player.pause()
        playing = false
        wantsPlayback = false
        resumeAfterRadio = false
        resumeAfterInterruption = false
        updatePlaybackStatus()
    }
    func togglePlayback() { playing ? pause() : resume() }
    func advance() {
        let snapshot = command(["op": "next"])
        guard !snapshot.isEmpty else { return }
        if snapshot["continue"] as? Bool == true {
            rebuild(start: playing)
        } else {
            player.pause()
            playing = false
            resumeAfterRadio = wantsPlayback
            updatePlaybackStatus()
            requestRadio()
        }
    }
    /// Past three seconds the core restarts the song instead of going back (it says `restart`).
    func previous() {
        let start = playing
        if command(["op": "previous", "position": elapsed])["restart"] as? Bool == true { seek(to: 0) } else { rebuild(start: start) }
    }
    /// Re-reads the playing song's metadata after likes or tag edits without touching audio.
    func refreshCurrentMetadata(_ id: String, patch: [String: Any?] = [:]) {
        guard currentSong["id"] as? String == id else { return }
        var song = (command([:])["current"] as? [String: Any]).flatMap { $0["id"] as? String == id ? $0 : nil } ?? currentSong
        for (key, value) in patch { song[key] = value ?? NSNull() }
        currentSong = song
        current = song["title"] as? String ?? current
        nowPlaying()
    }
    func refreshAttention() {
        guard let core else { attentionCount = 0; return }
        Task {
            let text = await Task.detached { try? core.attentionSummary(refresh: false) }.value
            let total = (decodeJSON(text ?? "{}")["total"] as? NSNumber)?.intValue ?? 0
            if total != attentionCount { attentionCount = total }
        }
    }
    /// Re-reads failed server jobs, so the badge never waits for Jobs to open.
    func checkServerAttention() async {
        guard let core else { return }
        _ = try? await Task.detached { try core.attentionSummary(refresh: true) }.value
        refreshAttention()
    }
    func reportProgress(position: Double? = nil, duration: Double? = nil, finished: Bool = false) {
        guard let core, let id = currentSong["id"] as? String else { return }
        try? core.playbackProgress(epoch: playbackEpoch, songId: id, position: position ?? elapsed, duration: duration ?? self.duration, playing: finished || (playing && player.timeControlStatus == .playing && player.rate > 0))
    }
    func nowPlaying() {
        let rate = playing && player.timeControlStatus == .playing ? player.rate : 0
        var info: [String: Any] = [MPMediaItemPropertyTitle: current, MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed, MPNowPlayingInfoPropertyPlaybackRate: rate]
        if let artist = currentSong["artist"] as? String, !artist.isEmpty { info[MPMediaItemPropertyArtist] = artist }
        if let album = currentSong["album"] as? String, !album.isEmpty { info[MPMediaItemPropertyAlbumTitle] = album }
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if let art = nowPlayingArt { info[MPMediaItemPropertyArtwork] = lockScreenArtwork(art) }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
    func reportPlaybackFailure(_ message: String) {
        playbackError = message
        toasts.show(message, style: .error)
    }

    func acquisitionState(for song: [String: Any]) -> AcquisitionState? {
        guard acquisitionCore === core, let id = song["id"] as? String else { return nil }
        return acquisitions[id]
    }

    func action(_ op: String, _ row: [String: Any]) {
        let id = row["id"] as? String ?? ""
        switch op {
        case "download":
            if isLibrarySong(row) { downloadSongs([row]) }
        case "cancelDownload":
            cancelDownload(row)
        case "removeDownload":
            removeDownload(row)
        case "acquire":
            guard isSongRow(row), id.hasPrefix("yt:") else { return }
            guard let core else {
                toasts.show("Could not add song to your server.", style: .error)
                return
            }
            if acquisitionCore !== core {
                acquisitionCore = core
                acquisitions = [:]
            }
            guard acquisitions[id] == nil else { return }
            acquisitions[id] = .adding
            let json = encodeJSON(row)
            Task {
                do {
                    _ = try await Task.detached { try core.acquireSong(songJson: json) }.value
                    guard self.core === core else { return }
                    acquisitions[id] = .queued
                    toasts.show("Adding to your server", style: .info)
                    changes.send(.management)
                } catch {
                    guard self.core === core else { return }
                    acquisitions[id] = nil
                    toasts.show("Could not add song to your server.", style: .error)
                }
            }
        case "playNext", "playLast":
            guard isSongRow(row), !id.isEmpty else { return }
            enqueue([row], last: op == "playLast")
        default: break
        }
    }
}

extension Music {
    /// Envelopes can contain pasted cookies: they are sent once and never stored, logged or echoed.
    func manage(_ command: [String: Any]) async -> Bool {
        guard let core else { return false }
        let envelope = encodeJSON(command)
        do {
            _ = try await Task.detached { try core.managementCommand(command: envelope) }.value
            changes.send(.management)
            Task { await checkServerAttention() }
            return true
        } catch { return false }
    }
    /// `extra` adds top-level fields such as `edits` (tag edits) or `playlistId` (album save target).
    @discardableResult
    func library(_ op: String, item: [String: Any], kind: String, extra: [String: Any] = [:]) async -> Bool {
        guard let core else {
            toasts.show("Cannot open local catalog.", style: .error)
            return false
        }
        var command: [String: Any] = ["op": op, "kind": kind, "item": item]
        command.merge(extra) { _, new in new }
        let envelope = encodeJSON(command)
        do {
            let result = decodeJSON(try await Task.detached { try core.libraryCommand(command: envelope) }.value)
            if let id = item["id"] as? String, kind == "songs" {
                switch op {
                // The core already removed the song from both queue lanes; restart only if it was playing.
                case "deleteSong": if id == currentSong["id"] as? String { rebuild(start: wantsPlayback) } else { refreshUpcoming() }
                case "save", "unsave": refreshCurrentMetadata(id, patch: ["starred": op == "save" ? "saved" : nil])
                case "editTags": refreshCurrentMetadata(id, patch: (extra["edits"] as? [String: Any] ?? [:]).mapValues { value -> Any? in value is NSNull ? nil : value })
                default: break
                }
            }
            let id = item["id"] as? String ?? item["browseId"] as? String ?? ""
            switch op {
            case "save", "unsave":
                changes.send(.library(id: id, kind: kind, saved: op == "save"))
                if kind == "songs" { changes.send(.queue) }
            case "editTags":
                changes.send(.tags)
                changes.send(.queue)
            case "deleteSong":
                changes.send(.library(id: id, kind: "songs", saved: false))
                changes.send(.queue)
            case "acquireAlbum":
                changes.send(.management)
                if let playlistID = extra["playlistId"] as? String { changes.send(.playlists(id: playlistID, deleted: false)) }
            default: break
            }
            let warning = op == "acquireAlbum" && (result["failed"] as? Int ?? 0) > 0
            toasts.show(libraryNotice(op, kind: kind, result: result), style: warning ? .error : .success)
            return true
        } catch {
            switch op {
            case "deleteSong": toasts.show("Song could not be deleted. Check the connection and retry.", style: .error)
            case "editTags": toasts.show("Tags could not be saved. Check the connection and retry.", style: .error)
            case "acquireAlbum": toasts.show("Could not add album to your server.", style: .error)
            default: toasts.show("Library could not be updated. Check the connection and retry.", style: .error)
            }
            return false
        }
    }
    func libraryNotice(_ op: String, kind: String, result: [String: Any]) -> String {
        switch (op, kind) {
        case ("save", "songs"): return "Added to Liked Songs"
        case ("unsave", "songs"): return "Removed from Liked Songs"
        case ("save", "artists"): return "Following artist"
        case ("unsave", "artists"): return "Unfollowed artist"
        case ("save", _): return "Saved to Your Library"
        case ("unsave", _): return "Removed from Your Library"
        case ("acquireAlbum", _):
            let queued = result["queued"] as? Int ?? 0
            let failed = result["failed"] as? Int ?? 0
            return failed > 0 ? "\(queued) songs queued, \(failed) failed. Open Jobs to retry." : "Adding to your server"
        case ("deleteSong", _): return "Deleted from server"
        case ("editTags", _): return "Tags updated"
        default: return "Library updated"
        }
    }
}

extension Music {
    /// Returns the core's result for callers that need the created playlist's ID.
    @discardableResult
    func mutatePlaylist(_ command: [String: Any]) async -> [String: Any]? {
        guard let core else {
            toasts.show("Cannot open local catalog.", style: .error)
            return nil
        }
        let envelope = encodeJSON(command)
        do {
            let value = decodeJSON(try await Task.detached { try core.playlistCommand(command: envelope) }.value)
            let id = (value["playlist"] as? [String: Any])?["id"] as? String ?? command["id"] as? String ?? ""
            changes.send(.playlists(id: id, deleted: command["op"] as? String == "delete"))
            if let warning = value["warning"] as? String, !warning.isEmpty {
                toasts.show(warning, style: .error)
            } else if (value["queued"] as? Int ?? 0) > 0 {
                changes.send(.management)
                toasts.show("Queued for download and playlist.", style: .info)
            } else {
                let message: String
                switch command["op"] as? String {
                case "create": message = "Playlist created"
                case "delete": message = "Playlist deleted"
                case "add": message = "Added to playlist"
                default: message = "Playlist updated"
                }
                toasts.show(message, style: .success)
            }
            return value
        } catch {
            toasts.show("Playlist could not be updated. Refresh and try again.", style: .error)
            return nil
        }
    }

    func editPlaylistTrack(_ operation: String, row: [String: Any], count: Int, delta: Int = 0) async {
        guard let index = row["playlistIndex"] as? Int, let id = row["playlistId"] as? String else { return }
        var command: [String: Any] = ["op": operation, "id": id, "songId": row["id"] ?? "", "index": index]
        if operation == "move" {
            command["from"] = index
            command["to"] = max(0, min(count - 1, index + delta))
        }
        await mutatePlaylist(command)
    }

    func downloadsChanged() {
        downloadStates.refresh(core)
        changes.send(.downloads)
        guard let core else { return }
        Task {
            let text = await Task.detached { try? core.storageStats() }.value
            let bytes = decodeJSON(text ?? "{}")["readyBytes"] as? UInt64 ?? 0
            if bytes != storageBytes { storageBytes = bytes }
        }
    }

    func downloadSongs(_ songs: [[String: Any]]) {
        guard !songs.isEmpty else { return }
        Task { await enqueueDownloads(songs) }
    }

    /// Saves a single download back into the catalog, used by Retry and by Undo.
    func retryDownload(_ song: [String: Any]) {
        guard isLibrarySong(song) else { return }
        downloadSongs([song])
    }

    func cancelDownload(_ song: [String: Any]) {
        guard let id = song["id"] as? String, !id.isEmpty else { return }
        guard let downloads else { toasts.show("Downloads are unavailable.", style: .error); return }
        Task {
            do {
                try await downloads.cancel(id)
                toasts.show("Download cancelled", style: .info)
            } catch { toasts.show("Couldn't cancel this download. Try again.", style: .error) }
        }
    }

    /// Removing a single song offers Undo, which downloads it again.
    func removeDownload(_ song: [String: Any]) {
        guard let id = song["id"] as? String, !id.isEmpty else { return }
        guard let downloads else { toasts.show("Downloads are unavailable.", style: .error); return }
        Task {
            do {
                try await downloads.remove(id)
                toasts.show("Download removed", style: .success) {
                    self.downloadSongs([song])
                }
            } catch { toasts.show("Couldn't remove this download. Try again.", style: .error) }
        }
    }

    func downloadCollection(_ kind: String, row: [String: Any]) {
        guard let id = row["id"] as? String, !id.isEmpty else { return }
        Task {
            do {
                let songs = downloadableRows(try await collectionSongs(kind, id: id))
                if songs.isEmpty { toasts.show("Nothing to download.", style: .info) }
                else { await enqueueDownloads(songs) }
            } catch { toasts.show("Could not download this collection.", style: .error) }
        }
    }

    private func enqueueDownloads(_ songs: [[String: Any]]) async {
        guard let downloads else {
            toasts.show("Downloads are unavailable.", style: .error)
            return
        }
        // A playlist can list the same song more than once. One offline copy is enough.
        var seen: Set<String> = []
        let unique = songs.filter { song in
            guard let id = song["id"] as? String else { return false }
            return seen.insert(id).inserted
        }
        guard !unique.isEmpty else { return }
        let result = await downloads.enqueueMany(unique)
        if result.failed > 0 {
            let message = result.started == 0 ? "Could not start downloading." : "\(result.started) started, \(result.failed) could not download."
            toasts.show(message, style: .error)
        } else if result.started > 0 {
            toasts.show("Downloading \(result.started) song\(result.started == 1 ? "" : "s")", style: .info)
        } else {
            toasts.show("Already downloaded or in progress.", style: .info)
        }
    }

    func removeAllDownloads() {
        guard let downloads else { toasts.show("Downloads are unavailable.", style: .error); return }
        let freed = storageBytes
        Task {
            do {
                try await downloads.removeAll()
                toasts.show(freed > 0 ? "All downloads removed. \(ByteCountFormatter.string(fromByteCount: Int64(freed), countStyle: .file)) freed." : "All downloads removed.", style: .success)
            } catch { toasts.show("Couldn't remove all downloads. Try again.", style: .error) }
        }
    }
}
