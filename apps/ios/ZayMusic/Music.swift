import SwiftUI
import UIKit
import Combine
import AVFoundation
import MediaPlayer
import os

/// Queue snapshots for playback only need current/modes/context; the full queue is for Queue screens.
private let playbackQueueView = #"{"view":"playback"}"#

/// MediaPlayer requests artwork off the main thread, so the handler must not be main-actor isolated.
func lockScreenArtwork(_ image: UIImage) -> MPMediaItemArtwork {
    MPMediaItemArtwork(boundsSize: image.size) { _ in image }
}

@MainActor final class Music: MusicState {
    let librarySync = LibrarySync()
    let changes = PassthroughSubject<CatalogChange, Never>()
    let toasts: Toasts
    let downloadStates = DownloadStates()
    let artCache = NSCache<NSString, UIImage>()
    private let artworkLoader = ArtworkLoader<UIImage>()
    var nowPlayingArt: UIImage?
    var wantsPlayback = false
    var resumeAfterRadio = false
    var radioTask: Task<Void, Never>?
    var timeObserver: Any?
    private var playbackStatusObserver: NSKeyValueObservation?
    private var currentItemObserver: NSKeyValueObservation?
    /// Increments for each explicit playback action or stop, so stale async starts are dropped.
    private var playbackIntent: UInt64 = 0
    private(set) var playbackTask: Task<Void, Never>?
    private var storageRead: Task<Void, Never>?
    var downloadObserver: NSObjectProtocol?
    var player = AVQueuePlayer()
    var core: NativeCore?
    var audioObservers: [NSObjectProtocol] = []
    var resumeAfterInterruption = false
    var observer: NSObjectProtocol?
    private var sequence = PlaybackSequence<AVPlayerItem>()
    /// Silent, bounded retry-then-skip bookkeeping for unavailable songs.
    var recovery = PlaybackRecovery()
    private let playbackLog = Logger(subsystem: "ZayMusic", category: "playback")
    private var explicitStart: (item: ObjectIdentifier, uptime: TimeInterval)?
    private var primeTask: Task<Void, Never>?
    private var primedItemID: ObjectIdentifier?
    private var tailAnalysis: Task<Void, Never>?
    private var finishedDuration: Double?
    private var bufferingItem: ObjectIdentifier?
    private var bufferTimeout: Task<Void, Never>?
    var itemObservers: [ObjectIdentifier: NSKeyValueObservation] = [:]
    /// The saved position to restore once the rebuilt current item is ready.
    var pendingResume: (item: ObjectIdentifier, position: Double)?
    var downloads: BackgroundDownloads?
    var fixture: Bool { nativeFixtureMode() }
    init(toasts: Toasts? = nil) {
        self.toasts = toasts ?? Toasts()
        super.init()
        core = NativeEnvironment.shared.core
        downloads = NativeEnvironment.shared.downloads
        if let core {
            if let cached = try? core.setting(key: "library.removed", value: nil),
               let removed = try? JSONDecoder().decode(Set<String>.self, from: Data(cached.utf8)) {
                savedSongs = SavedSongs(removed: removed)
            }
            let snapshot = decodeJSON((try? core.queueCommand(command: playbackQueueView)) ?? "{}")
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
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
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
        librarySync.attach(to: self)
        if !fixture { PlaylistLabelOutboxRunner.shared.attach(music: self) }
        downloadsChanged()
    }
    private func observePlaybackClock() {
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 5, preferredTimescale: 600), queue: .main) { [weak self, weak player] _ in
            Task { @MainActor in
                guard let self, self.player === player else { return }
                self.synchronizePlayback()
                self.reportProgress()
                self.savePositionWhilePlaying()
                self.preparePlaybackEnd()
                self.nowPlaying()
                self.requestRadio()
            }
        }
        // A gapless transition need not change timeControlStatus. Always read
        // the live item on the main actor, even for a delayed observation.
        let changed: @Sendable (AVQueuePlayer) -> Void = { [weak self] observedPlayer in
            Task { @MainActor in
                guard let self, self.player === observedPlayer else { return }
                if self.player.currentItem === self.sequence.active { self.updatePlaybackStatus() }
                else { self.synchronizePlayback() }
            }
        }
        currentItemObserver = player.observe(\.currentItem, options: [.new]) { observed, _ in changed(observed) }
        playbackStatusObserver = player.observe(\.timeControlStatus, options: [.new]) { observed, _ in changed(observed) }
    }
    private func updatePlaybackStatus() {
        guard player.currentItem === sequence.active else { return }
        let waiting = playing && player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        if buffering != waiting { buffering = waiting }
        let item = waiting ? player.currentItem : nil
        let key = item.map(ObjectIdentifier.init)
        if key != bufferingItem {
            bufferingItem = key
            bufferTimeout?.cancel()
            if let item {
                let seconds = isLibraryStream(item) ? 8 : 20
                bufferTimeout = Task { [weak self, weak item] in
                    do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                    guard let self, let item, self.player.currentItem === item,
                          self.playing, self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate else { return }
                    self.itemFailed(item, error: URLError(.timedOut))
                }
            }
        }
        // First audible playback wins: upcoming items are primed only once the
        // current item is actually playing (or by the deferred fallback below).
        if player.timeControlStatus == .playing, let item = player.currentItem {
            if let tap = explicitStart, tap.item == ObjectIdentifier(item) {
                explicitStart = nil
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - tap.uptime) * 1000)
                playbackLog.debug("Tap to playing \(elapsed)ms (timeControlStatus)")
            }
            primeUpcomingNow(item)
            preparePlaybackEnd()
        }
        nowPlaying()
    }
    func resetSavedVolume(for core: NativeCore) async {
        let snapshot = await Task.detached(priority: .utility) {
            guard core.volume() != 1 else { return [String: Any]() }
            do {
                try core.setVolume(volume: 1)
                return decodeJSON(try core.queueCommand(command: playbackQueueView))
            } catch { return [:] }
        }.value
        guard self.core === core, (snapshot["playbackEpoch"] as? NSNumber)?.uint64Value == playbackEpoch,
              snapshot["gain"] is NSNumber else { return }
        applyGain(snapshot)
    }
    /// Applies the phone's hotter ReplayGain target, never past unity or the listener's volume.
    private func applyGain(_ snapshot: [String: Any]) {
        let gain = (snapshot["gain"] as? NSNumber)?.doubleValue ?? 1
        let volume = (snapshot["volume"] as? NSNumber)?.doubleValue ?? 1
        player.volume = playerVolume(gain: gain, volume: volume)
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
        _ = beginPlaybackIntent()
        savePosition()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        playbackStatusObserver?.invalidate()
        currentItemObserver?.invalidate()
        player.pause()
        clearItems()
        // Objects created before a media-server reset are invalid; recreate the native player.
        player = AVQueuePlayer()
        observePlaybackClock()
        playing = false
        wantsPlayback = false
        resumeAfterInterruption = false
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        rebuild(start: false)
    }
    private func beginPlaybackIntent() -> UInt64 {
        playbackTask?.cancel()
        playbackTask = nil
        if startingStationID != nil { startingStationID = nil }
        playbackIntent = core?.beginPlaybackRequest() ?? (playbackIntent &+ 1)
        return playbackIntent
    }
    /// Queue screens load their own rows. Player controls only need a compact snapshot.
    func command(_ value: [String: Any]) -> [String: Any] {
        guard let core else { toasts.show("Cannot open local catalog.", style: .error); return [:] }
        do {
            var request = value
            request["view"] = "playback"
            let result = decodeJSON(try core.queueCommand(command: encodeJSON(request)))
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
        if let epoch = (snapshot["playbackEpoch"] as? NSNumber)?.uint64Value, epoch != playbackEpoch { playbackEpoch = epoch }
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
    var elapsed: Double {
        let time = sequence.active?.currentTime().seconds ?? finishedDuration ?? 0
        return time.isFinite ? max(0, time) : 0
    }
    var duration: Double {
        if let finishedDuration { return finishedDuration }
        let item = sequence.active
        return playbackDuration(item: item?.duration.seconds ?? .nan, end: item?.forwardPlaybackEndTime.seconds ?? .nan,
                                catalog: (currentSong["duration"] as? NSNumber)?.doubleValue ?? 0)
    }
    var progressFraction: Double { duration > 0 ? min(1, elapsed / duration) : 0 }
    func seek(to seconds: Double) {
        guard let item = sequence.active, player.currentItem === item, seconds.isFinite else { return }
        let target = max(0, duration > 0 ? min(seconds, duration) : seconds)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600)) { [weak self, weak item] finished in
            Task { @MainActor in
                guard finished, let self, let item, self.player.currentItem === item else { return }
                self.nowPlaying()
            }
        }
        savePosition(target)
    }

    /// Probe only the playing track, after startup. Let a stream get past its
    /// opening buffer before spending any bandwidth on an optional tail read.
    private func preparePlaybackEnd() {
        guard tailAnalysis == nil, playing, player.timeControlStatus == .playing,
              let item = sequence.active, player.currentItem === item,
              let url = (item as? OfflineOpusItem)?.file ?? (item.asset as? AVURLAsset)?.url else { return }
        let length = item.duration.seconds
        guard length.isFinite, length > 1, url.isFileURL || elapsed >= 4 else { return }
        tailAnalysis = Task.detached(priority: .utility) { [weak self, weak item] in
            guard let end = await PlaybackAudio.endTime(url: url, duration: length), !Task.isCancelled else { return }
            await self?.applyPlaybackEnd(end, measuredDuration: length, to: item)
        }
    }

    private func applyPlaybackEnd(_ end: Double, measuredDuration: Double, to item: AVPlayerItem?) {
        guard let item, item === sequence.active, player.currentItem === item,
              abs(item.duration.seconds - measuredDuration) < 0.15 else { return }
        // A seek may have landed in the measured silence during the read.
        let boundary = max(end, elapsed + 0.1)
        guard boundary < item.duration.seconds else { return }
        item.forwardPlaybackEndTime = CMTime(seconds: boundary, preferredTimescale: 48_000)
        nowPlaying()
    }

    /// The core ignores reports from an older epoch or song, so late clocks never overwrite a newer track.
    func savePosition(_ position: Double? = nil) {
        guard let core, let id = currentSong["id"] as? String, let item = sequence.active, player.currentItem === item else { return }
        try? core.savePlaybackPosition(epoch: playbackEpoch, songId: id, position: position ?? elapsed)
    }
    func savePositionWhilePlaying() {
        guard playing, player.timeControlStatus == .playing, player.rate > 0 else { return }
        savePosition()
    }
    /// Cover art through the shared core cache; nil means "keep the placeholder".
    func cachedArtwork(_ item: [String: Any], size: Int) -> UIImage? {
        guard core != nil, let key = artworkCacheKey(item, size: size) else { return nil }
        return artCache.object(forKey: key as NSString)
    }
    func artwork(_ item: [String: Any], size: Int) async -> UIImage? {
        guard let core, let key = artworkCacheKey(item, size: size) else { return nil }
        if let cached = artCache.object(forKey: key as NSString) { return cached }
        return await artworkLoader.load(key: key, cached: { [weak self] key in
            self?.artCache.object(forKey: key as NSString)
        }, fetch: {
            // Encoding, the core read and the bitmap decode all stay off the main thread.
            await Task.detached(priority: .utility) { () -> UIImage? in
                let json = encodeJSON(item)
                guard let data = try? core.artwork(itemJson: json, size: UInt32(size)),
                      let image = UIImage(data: data) else { return nil }
                return image.preparingForDisplay() ?? image
            }.value
        }, store: { [weak self] key, image in
            self?.artCache.setObject(image, forKey: key as NSString)
        })
    }
    func setCurrent(_ song: [String: Any]?) {
        currentSong = song ?? [:]
        current = song?["title"] as? String ?? "Nothing playing"
        nowPlayingArt = nil
        guard let song else { return }
        let core = self.core
        Task {
            let image = await self.artwork(song, size: 600)
            guard self.core === core, self.currentSong["id"] as? String == song["id"] as? String else { return }
            self.nowPlayingArt = image
            self.nowPlaying()
        }
    }
    /// Register the tap immediately, then prepare the selection and persist it
    /// off the main thread. The core checks the ticket again at the queue lock.
    private func startPlayback(context: [String: Any], tapped: TimeInterval? = nil,
                               failure: String = "Could not start playback.",
                               waitingForStation: Bool = false,
                               selection: @escaping @Sendable () -> [String: Any]) {
        guard let core else { reportPlaybackFailure("Couldn’t open your music."); return }
        let intent = beginPlaybackIntent()
        if waitingForStation { startingStationID = context["id"] as? String }
        wantsPlayback = true
        recovery.beginExplicitPlayback()
        playbackTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            do {
                let snapshot = try await Task.detached(priority: .userInitiated) {
                    var request = selection()
                    request["context"] = context
                    let text = try core.playRequest(request: intent, command: encodeJSON(request))
                    return decodeJSON(text)
                }.value
                guard let self, !Task.isCancelled, self.core === core, self.playbackIntent == intent else { return }
                self.playbackTask = nil
                if waitingForStation { self.startingStationID = nil }
                if snapshot["emptyLibrary"] as? Bool == true {
                    self.continuePreviousQueue()
                    let artist = context["name"] as? String ?? "this artist"
                    self.toasts.show("No songs by \(artist) in your library yet.", style: .info)
                    return
                }
                if let warning = snapshot["warning"] as? String, !warning.isEmpty {
                    self.toasts.show(warning, style: .info)
                }
                // The core has installed a new queue. A slow previous
                // station must not occupy the new one's priming slot.
                self.radioTask?.cancel()
                self.radioTask = nil
                if self.loadingStation { self.loadingStation = false }
                self.applyModes(snapshot)
                if !context.isEmpty && self.playbackMode != .songRadio { self.changes.send(.recentContexts) }
                if self.playbackMode != .songRadio || !self.keepRadioSeedPlaying(snapshot) {
                    self.rebuild(start: self.wantsPlayback, tappedAt: tapped, snapshot: snapshot)
                }
                if self.playbackMode.isStation { self.requestRadio() }
            } catch {
                guard let self, !Task.isCancelled, self.core === core, self.playbackIntent == intent else { return }
                self.playbackTask = nil
                if waitingForStation { self.startingStationID = nil }
                self.continuePreviousQueue()
                self.reportPlaybackFailure(failure)
            }
        }
    }

    /// Starting radio from Now Playing only replaces the upcoming tracks.
    /// Leave the current item and its audio buffer in place.
    private func keepRadioSeedPlaying(_ snapshot: [String: Any]) -> Bool {
        guard let song = snapshot["current"] as? [String: Any], let id = song["id"] as? String,
              currentSong["id"] as? String == id, let item = player.currentItem,
              sequence.active === item, item.status != .failed else { return false }
        resumeAfterRadio = false
        primeTask?.cancel()
        primeTask = nil
        primedItemID = ObjectIdentifier(item)
        discardUpcoming(from: 1)
        currentSong = song
        current = song["title"] as? String ?? current
        applyGain(snapshot)
        savePosition()
        if wantsPlayback && !playing { resume() }
        else { updatePlaybackStatus() }
        return true
    }

    /// An unsuccessful selection can arrive while the old queue is waiting for its next song.
    private func continuePreviousQueue() {
        synchronizePlayback()
        wantsPlayback = playing || resumeAfterRadio
        if resumeAfterRadio { requestRadio() }
    }

    /// A search hit starts its own radio seed and leaves explicit requests intact.
    func playSearchResult(_ song: [String: Any]) {
        startPlayback(context: [:], tapped: ProcessInfo.processInfo.systemUptime) {
            ["op": "tap", "songs": [song], "fromSearch": true]
        }
    }

    func playRows(_ rows: [[String: Any]], sections: [Range<Int>], at index: Int, context: [String: Any]) {
        guard rows.indices.contains(index), isSongRow(rows[index]) else { return }
        startPlayback(context: context, tapped: ProcessInfo.processInfo.systemUptime) {
            guard let selection = playbackContext(rows, sections: sections, selected: index) else { return [:] }
            return ["op": "tap", "songs": selection.songs, "index": selection.index]
        }
    }

    func jumpToQueueRow(_ row: [String: Any]) {
        guard let lane = row["queueLane"] as? String, let index = row["queueIndex"] as? Int else { return }
        _ = beginPlaybackIntent()
        let snapshot = command(["op": lane == "priority" ? "jumpSecondary" : "jump", "index": index])
        guard !snapshot.isEmpty else { return }
        recovery.beginExplicitPlayback()
        rebuild(snapshot: snapshot)
    }

    /// The playing song as a song row, whatever kind of page the tab underneath shows.
    var currentSongRow: [String: Any] { var song = currentSong; if !song.isEmpty { song["browseKind"] = "songs" }; return song }
    /// Labels and Liked Songs start shuffled. Albums play in track order.
    func playCollection(_ songs: [[String: Any]], context: [String: Any]) {
        guard !songs.isEmpty else { return }
        startPlayback(context: context) { ["op": "collection", "songs": songs] }
    }

    func playShortcut(_ item: [String: Any]) {
        startPlayback(context: item, failure: "Could not play \(rowTitle(item)). Check the connection and retry.") {
            ["op": "shortcut"]
        }
    }

    private var canExtendQueue: Bool {
        playbackMode.canExtend(autoplay: autoplay)
    }

    func requestRadio() {
        guard !fixture || playbackMode == .songRadio,
              wantsPlayback, canExtendQueue, radioTask == nil, playbackTask == nil, let core else { return }
        let intent = playbackIntent
        if playbackMode.isStation && radioError.isEmpty && player.items().count <= 1 {
            loadingStation = true
        }
        radioTask = Task {
            let extended = await Task.detached { (try? core.ensureRadio()) ?? false }.value
            guard !Task.isCancelled else { return }
            self.radioTask = nil
            if self.loadingStation { self.loadingStation = false }
            // A server switch or newer playback action during the request leaves this answering for the old state.
            guard self.core === core, self.playbackIntent == intent else {
                // A newer track may have tried to prime radio while this
                // task occupied the slot. An in-progress start primes itself.
                if self.playbackTask == nil { self.requestRadio() }
                return
            }
            // Surface the core's radio error (or clear it) without changing the queue.
            let snapshot = decodeJSON((try? core.queueCommand(command: playbackQueueView)) ?? "{}")
            let hadError = !self.radioError.isEmpty
            self.applyModes(snapshot)
            guard self.wantsPlayback else { return }
            // A skip during the first station request supersedes its UI
            // callback. The next request can already have the songs waiting.
            let ready = (snapshot["upcoming"] as? [[String: Any]])?.isEmpty == false
            if self.resumeAfterRadio && (extended || ready) {
                self.resumeAfterRadio = false
                let snapshot = self.command(["op": "next"])
                if snapshot["continue"] as? Bool == true { self.rebuild(snapshot: snapshot) }
            } else if extended || (ready && self.playbackMode.isStation && self.player.items().count <= 1) {
                self.topUpUpcoming(snapshot: snapshot)
            } else if !ready && !hadError && !self.radioError.isEmpty && self.playbackMode == .songRadio {
                self.toasts.show("YouTube Music couldn’t load more songs for this station.", style: .info)
            }
        }
    }
    func setAutoplay(_ enabled: Bool) {
        do {
            guard let core else { throw CocoaError(.fileNoSuchFile) }
            try core.setAutoplay(enabled: enabled)
            autoplay = enabled
            if enabled { requestRadio() }
            else { refreshUpcoming() }
        } catch { toasts.show("Autoplay could not be updated.", style: .error) }
    }
    /// While a previous build's AAC file waits for its upgrade, prefer
    /// the original online. The older file is still available during outages.
    private func playbackURL(_ core: NativeCore, _ song: [String: Any], forceRemote: Bool = false) throws -> URL {
        let json = encodeJSON(song)
        guard var url = URL(string: try core.mediaUrl(songJson: json, download: forceRemote)) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        if librarySync.online, url.isFileURL, url.pathExtension == "m4a", needsPhoneMP4(song),
           let remote = URL(string: try core.mediaUrl(songJson: json, download: true)) {
            url = remote
        }
        return phoneAudioURL(url, supportsOpus: phoneSupportsOpus)
    }

    /// Start one bounded warm-up per screen, skipping known library copies.
    func preparePreview(_ ids: [String]) async {
        guard !fixture, let core, !ids.isEmpty, !Task.isCancelled else { return }
        await Task.detached(priority: .utility) {
            let videos = ids.compactMap { id -> String? in
                let video = String(id.dropFirst(3))
                return (try? core.setting(key: "library.video." + video, value: nil)) == "null" ? video : nil
            }
            guard !videos.isEmpty else { return }
            _ = try? core.api(service: "fetch", endpoint: "preview/warm", method: "POST",
                              parameters: encodeJSON(["videoIds": videos]))
        }.value
    }

    private func topUpUpcoming(snapshot: [String: Any]? = nil) {
        guard let core, let current = player.currentItem, current === sequence.active else { return }
        let started = ProcessInfo.processInfo.systemUptime
        let plan = snapshot ?? decodeJSON((try? core.queueCommand(command: playbackQueueView)) ?? "{}")
        guard (plan["playbackEpoch"] as? NSNumber)?.uint64Value == playbackEpoch,
              (plan["current"] as? [String: Any])?["id"] as? String == sequence.entries.first?.songID,
              player.currentItem === current,
              let upcoming = plan["upcoming"] as? [[String: Any]] else { return }
        let nextSongs = upcoming.prefix(2)
        let existing = sequence.matchingUpcoming(nextSongs.map { $0["id"] as? String ?? "" })
        discardUpcoming(from: 1 + existing)
        for next in nextSongs.dropFirst(existing) {
            guard let id = next["id"] as? String, let url = try? playbackURL(core, next),
                  player.currentItem === current else { break }
            player.insert(makeItem(url, songID: id), after: player.items().last)
        }
        primedItemID = ObjectIdentifier(current)
        let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
        playbackLog.debug("prime upcoming \(ms)ms")
        Task.detached { try? core.warmUpcoming() }
    }

    /// Queue preparation must never delay the first audible note, especially for
    /// streamed songs whose upcoming URLs cost core/network work. Priming waits
    /// until the current item is playing, with this timer only as a fallback if
    /// the playing transition is missed.
    private func scheduleUpcomingPriming(_ item: AVPlayerItem) {
        guard primedItemID != ObjectIdentifier(item), primeTask == nil else { return }
        primeTask = Task { [weak self, weak item] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, let item, !Task.isCancelled else { return }
            self.primeTask = nil
            self.primeUpcomingNow(item)
        }
    }

    private func primeUpcomingNow(_ item: AVPlayerItem) {
        guard player.currentItem === item, sequence.active === item, primedItemID != ObjectIdentifier(item) else { return }
        primeTask?.cancel()
        primeTask = nil
        topUpUpcoming()
        requestRadio()
    }
    func shuffle(_ density: String, songs: [[String: Any]], context: [String: Any]) {
        guard !songs.isEmpty else { return }
        startPlayback(context: context, failure: "Could not prepare shuffle.") {
            ["op": "shuffle", "songs": songs, "density": density]
        }
    }
    /// Artist radio seeds from a capped Popular list; library shuffle lets the core query saved credits.
    func startArtistRadio(_ action: ArtistRadioAction, context: [String: Any], title: String,
                          popular: [[String: Any]], fallback: [[String: Any]]) {
        guard let request = artistRadioRequest(action, context: context, title: title,
                                               popular: popular, fallback: fallback) else { return }
        startPlayback(context: request.context, tapped: ProcessInfo.processInfo.systemUptime,
                      failure: request.failure, waitingForStation: request.waitingForStation) {
            request.selection
        }
    }

    func startSongRadio(_ song: [String: Any]) {
        guard let request = songRadioRequest(song) else { return }
        startPlayback(context: request.context, tapped: ProcessInfo.processInfo.systemUptime,
                      failure: "Couldn’t start song radio.") {
            request.selection
        }
    }

    func refreshUpcoming() {
        synchronizePlayback()
        topUpUpcoming()
    }
    /// Every queued AVPlayerItem is tracked so stale end and failure events are ignored.
    private func makeItem(_ url: URL, songID: String) -> AVPlayerItem {
        let item = url.isFileURL && url.pathExtension == "zopus"
            ? OfflineOpusItem(file: url) : AVPlayerItem(url: url)
        if url.pathExtension == "m3u8" { item.preferredForwardBufferDuration = 8 }
        let key = ObjectIdentifier(item)
        sequence.append(item, songID: songID)
        itemObservers[key] = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            let status = item.status
            let error = item.error
            Task { @MainActor in
                if status == .failed { self?.itemFailed(item, error: error) } else if status == .readyToPlay { self?.itemReady(item) }
            }
        }
        return item
    }
    private func discardUpcoming(from index: Int) {
        for item in sequence.discard(from: index) {
            itemObservers.removeValue(forKey: ObjectIdentifier(item))?.invalidate()
            player.remove(item)
        }
    }

    private func retireActiveItem() {
        guard let item = sequence.active else { return }
        tailAnalysis?.cancel(); tailAnalysis = nil
        primeTask?.cancel(); primeTask = nil; primedItemID = nil
        pendingResume = nil
        explicitStart = nil
        itemObservers.removeValue(forKey: ObjectIdentifier(item))?.invalidate()
        sequence.consumeFirst()
    }

    private func clearItems() {
        finishedDuration = nil
        tailAnalysis?.cancel(); tailAnalysis = nil
        for observation in itemObservers.values { observation.invalidate() }
        itemObservers.removeAll()
        sequence = PlaybackSequence()
        pendingResume = nil
        player.removeAllItems()
    }

    func itemReady(_ item: AVPlayerItem) {
        guard sequence.active === item, player.currentItem === item else { return }
        preparePlaybackEnd()
        nowPlaying()
        guard let pending = pendingResume, pending.item == ObjectIdentifier(item) else { return }
        pendingResume = nil
        if elapsed < pending.position - 1 { player.seek(to: CMTime(seconds: pending.position, preferredTimescale: 600)) }
    }
    private func isLibraryStream(_ item: AVPlayerItem) -> Bool {
        guard let url = (item.asset as? AVURLAsset)?.url else { return false }
        return url.lastPathComponent == "original.mp4" && url.path.contains("/api/fetch/audio/")
    }
    /// A failed item never leaves the UI claiming to play. Broken preloads are dropped and
    /// rebuilt when the queue reaches them. A failed current song is retried once
    /// automatically, then skipped; recovery stops silently after a bounded run
    /// of skips, so stale callbacks and repeat generation cannot loop forever.
    func itemFailed(_ item: AVPlayerItem?, error: Error?) {
        guard let item, let index = sequence.index(of: item) else { return }
        if index > 0 {
            // A failed preload invalidates the rest of that prepared order.
            // If it has already become current, settle its predecessor first.
            if sequence.completedCount(before: player.currentItem) >= index {
                synchronizePlayback()
                if sequence.active === item { itemFailed(item, error: error) }
            } else {
                discardUpcoming(from: index)
            }
            return
        }
        let failedURL = (item as? OfflineOpusItem)?.file ?? (item.asset as? AVURLAsset)?.url
        var fallback: URL?
        if wantsPlayback, let core, let failedURL {
            let json = encodeJSON(currentSong)
            // A queued file may have been retired, or a stream may have
            // finished downloading since it was prepared. Prefer the new
            // local copy in both cases, including in airplane mode.
            if let text = try? core.mediaUrl(songJson: json, download: false),
               let saved = URL(string: text), saved.isFileURL, saved != failedURL {
                fallback = saved
            } else if needsPhoneMP4(currentSong), failedURL.query == nil,
                      isLibraryStream(item) || (failedURL.isFileURL && failedURL.pathExtension == "mp4"),
                      let text = try? core.mediaUrl(songJson: json, download: true), let remote = URL(string: text) {
                fallback = phoneAudioURL(remote, supportsOpus: false)
            }
        }
        handleUnavailablePlayback(songID: currentSong["id"] as? String, fallback: fallback)
    }

    /// Routes one unavailable song through the bounded recovery: retry it once
    /// (with the alternate source when there is one), skip to the next queue
    /// song, or stop silently. Paused playback just drops the dead item; pressing
    /// Play starts a fresh recovery episode.
    private func handleUnavailablePlayback(songID: String?, fallback: URL?) {
        guard wantsPlayback, let songID, !songID.isEmpty else { stopAfterFailure(); return }
        switch recovery.failure(songID: songID, currentSongID: currentSong["id"] as? String ?? "") {
        case .ignoreStale:
            return
        case .retrySameSong:
            if elapsed > 0 { savePosition() }
            rebuild(start: true, forceRemote: true, fallback: fallback)
        case .skipToNext:
            skipAfterFailure()
        case .stop:
            stopAfterFailure()
        }
    }

    private func skipAfterFailure() {
        let wanted = wantsPlayback
        let snapshot = command(["op": "next"])
        guard snapshot["continue"] as? Bool == true else {
            stopAfterFailure()
            // Radio may extend an exhausted queue, but only while the bounded
            // skip run has not already stopped recovery.
            if wanted, canExtendQueue, recovery.consecutiveSkips < PlaybackRecovery.maxConsecutiveSkips {
                wantsPlayback = true
                resumeAfterRadio = true
                requestRadio()
            }
            return
        }
        rebuild(start: wanted, snapshot: snapshot)
    }

    /// Silent end to a failed episode: the current song stays on screen, paused,
    /// with the core queue untouched beyond any skips already taken.
    private func stopAfterFailure() {
        _ = beginPlaybackIntent()
        explicitStart = nil
        primeTask?.cancel(); primeTask = nil; primedItemID = nil
        bufferTimeout?.cancel(); bufferTimeout = nil; bufferingItem = nil
        player.pause()
        playing = false; wantsPlayback = false; resumeAfterRadio = false
        clearItems()
        updatePlaybackStatus()
    }
    /// Reuse an existing snapshot. Recovery reads the latest state after intervening edits.
    func rebuild(start: Bool = true, forceRemote: Bool = false, fallback: URL? = nil,
                 tappedAt: TimeInterval? = nil,
                 snapshot queuedSnapshot: [String: Any]? = nil) {
        explicitStart = nil
        primeTask?.cancel(); primeTask = nil; primedItemID = nil
        bufferTimeout?.cancel(); bufferTimeout = nil; bufferingItem = nil
        wantsPlayback = start
        resumeAfterRadio = false
        player.pause(); clearItems()
        guard let core else {
            playing = false
            wantsPlayback = false
            setCurrent(nil)
            updatePlaybackStatus()
            return
        }
        // Measure everything up to the play request: for streamed (not
        // downloaded) songs this is the work that delays the first audible note.
        let started = ProcessInfo.processInfo.systemUptime
        let snapshot = queuedSnapshot ?? command([:])
        guard let song = snapshot["current"] as? [String: Any] else { playing = false; wantsPlayback = false; setCurrent(nil); updatePlaybackStatus(); return }
        do {
            let url = try fallback ?? playbackURL(core, song, forceRemote: forceRemote)
            let item = makeItem(url, songID: song["id"] as? String ?? "")
            if let tappedAt { explicitStart = (ObjectIdentifier(item), tappedAt) }
            player.insert(item, after: nil)
            setCurrent(song)
            // Launch, recovery and rebuilt queues continue from the core's saved position.
            let resumeAt = (snapshot["resumePosition"] as? NSNumber)?.doubleValue ?? 0
            if resumeAt > 0 {
                pendingResume = (ObjectIdentifier(item), resumeAt)
                player.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600))
            }
            applyGain(snapshot)
            // Play first. Upcoming items are primed afterwards (see
            // scheduleUpcomingPriming), so their URL preparation and warming
            // cannot compete with this song's first audio.
            if start { resume() } else { playing = false; updatePlaybackStatus() }
            let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            playbackLog.debug("rebuild play requested after \(ms)ms \(url.isFileURL ? "local" : "stream")")
        } catch {
            if player.currentItem == nil { setCurrent(song) }
            handleUnavailablePlayback(songID: song["id"] as? String, fallback: nil)
        }
    }
    private func reachedQueueEnd() {
        playing = false
        if !canExtendQueue && playbackTask == nil { wantsPlayback = false }
        resumeAfterRadio = wantsPlayback && canExtendQueue
        updatePlaybackStatus()
        requestRadio()
    }

    func didFinish(_ item: AVPlayerItem?) {
        guard let item, sequence.index(of: item) != nil else { return }
        sequence.ended(item)
        synchronizePlayback()
    }

    /// Advance the shared queue exactly once per departed item. The item
    /// observer, end notification, status and periodic clock all converge here.
    func synchronizePlayback() {
        // A detached selection can have installed its new core queue just
        // before the main actor receives it. Never advance it for the old audio.
        guard playbackTask == nil else { return }
        let count = sequence.completedCount(before: player.currentItem)
        guard count > 0 else { return }
        var advanced = [String: Any]()
        for _ in 0..<count {
            guard let item = sequence.active else { return }
            if item.status == .failed { itemFailed(item, error: item.error); return }
            let end = duration
            reportProgress(position: end, duration: end, finished: true)
            recovery.noteSongCompleted()
            retireActiveItem()
            advanced = command(["op": "next"])
            guard advanced["continue"] as? Bool == true else {
                player.pause()
                clearItems()
                finishedDuration = end
                reachedQueueEnd()
                return
            }
            // Recover a missing preload or a changed plan without ever
            // attaching one song's metadata to another song's audio.
            guard let song = advanced["current"] as? [String: Any],
                  let next = sequence.entries.first, next.songID == song["id"] as? String else {
                rebuild(start: wantsPlayback, snapshot: advanced)
                return
            }
            setCurrent(song)
        }
        if player.currentItem == nil {
            rebuild(start: wantsPlayback, snapshot: advanced)
            return
        }
        finishHandoff(advanced)
    }

    private func finishHandoff(_ snapshot: [String: Any]) {
        applyGain(snapshot)
        nowPlaying()
        topUpUpcoming(snapshot: snapshot)
        updatePlaybackStatus()
        requestRadio()
    }
    func resume() {
        if player.currentItem == nil || player.currentItem?.status == .failed {
            // Pressing Play after recovery stopped (or on a restored song with
            // no item) is a new explicit start, so its retries begin fresh.
            _ = beginPlaybackIntent()
            recovery.beginExplicitPlayback()
            rebuild(start: true)
            return
        }
        try? AVAudioSession.sharedInstance().setActive(true)
        playing = true
        wantsPlayback = true
        // Start on the first playable buffer. AVQueuePlayer still manages
        // rebuffering after startup and the existing timeout bounds stalls.
        player.playImmediately(atRate: 1)
        updatePlaybackStatus()
        if let item = player.currentItem { scheduleUpcomingPriming(item) }
        // A station can finish loading in the core while paused, after this
        // item was already marked as primed. Attach those songs on resume.
        if playbackMode.isStation && player.items().count <= 1 { requestRadio() }
    }
    func pause() {
        _ = beginPlaybackIntent()
        explicitStart = nil
        savePosition()
        player.pause()
        playing = false
        wantsPlayback = false
        resumeAfterRadio = false
        resumeAfterInterruption = false
        synchronizePlayback()
        updatePlaybackStatus()
    }
    func togglePlayback() { playing ? pause() : resume() }
    func advance() {
        _ = beginPlaybackIntent()
        synchronizePlayback()
        let snapshot = command(["op": "next"])
        guard !snapshot.isEmpty else { return }
        recovery.beginExplicitPlayback()
        guard snapshot["continue"] as? Bool == true else {
            player.pause()
            reachedQueueEnd()
            return
        }

        // A manual skip can use the buffer that would play at a natural end.
        // Retire the skipped item without reporting it as a completed listen.
        if let item = sequence.active, player.currentItem === item,
           let next = sequence.entries.dropFirst().first, next.item.status != .failed,
           let song = snapshot["current"] as? [String: Any], next.songID == song["id"] as? String {
            retireActiveItem()
            player.advanceToNextItem()
            if player.currentItem === next.item {
                if !playing { player.pause() }
                else if player.timeControlStatus == .paused { player.playImmediately(atRate: 1) }
                setCurrent(song)
                finishHandoff(snapshot)
                return
            }
        }
        rebuild(start: playing, snapshot: snapshot)
    }
    /// Past three seconds the core restarts the song instead of going back (it says `restart`).
    func previous() {
        _ = beginPlaybackIntent()
        synchronizePlayback()
        recovery.beginExplicitPlayback()
        let start = playing
        let snapshot = command(["op": "previous", "position": elapsed])
        if snapshot["restart"] as? Bool == true { seek(to: 0) } else { rebuild(start: start, snapshot: snapshot.isEmpty ? nil : snapshot) }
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
    func reportProgress(position: Double? = nil, duration: Double? = nil, finished: Bool = false) {
        guard let core, let id = currentSong["id"] as? String,
              finished || (sequence.active != nil && player.currentItem === sequence.active) else { return }
        try? core.playbackProgress(epoch: playbackEpoch, songId: id, position: position ?? elapsed, duration: duration ?? self.duration, playing: finished || (playing && player.timeControlStatus == .playing && player.rate > 0))
    }
    func nowPlaying() {
        guard player.currentItem === sequence.active else { return }
        let rate = playing && player.timeControlStatus == .playing ? player.rate : 0
        var info: [String: Any] = [MPMediaItemPropertyTitle: current, MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed, MPNowPlayingInfoPropertyPlaybackRate: rate]
        if let artist = currentSong["artist"] as? String, !artist.isEmpty { info[MPMediaItemPropertyArtist] = artist }
        if let album = currentSong["album"] as? String, !album.isEmpty { info[MPMediaItemPropertyAlbumTitle] = album }
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if let art = nowPlayingArt { info[MPMediaItemPropertyArtwork] = lockScreenArtwork(art) }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
    func reportPlaybackFailure(_ message: String) {
        toasts.show(message, style: .error)
    }

    func action(_ op: String, _ row: [String: Any]) {
        let id = row["id"] as? String ?? ""
        switch op {
        case "playNext", "playLast":
            guard isSongRow(row), !id.isEmpty else { return }
            enqueue([row], last: op == "playLast")
        default: break
        }
    }
}

extension Music {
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
            guard self.core === core else { return false }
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
                changes.send(.tags(artists: nil))
                changes.send(.queue)
            case "deleteSong":
                changes.send(.library(id: id, kind: "songs", saved: false))
                changes.send(.queue)
            case "acquireAlbum":
                changes.send(.management)
                if let playlistID = extra["playlistId"] as? String { changes.send(.playlists(id: playlistID, deleted: false)) }
            default: break
            }
            toasts.show(libraryNotice(op, kind: kind, result: result), style: .success)
            return true
        } catch {
            switch op {
            case "deleteSong": toasts.show("Song could not be deleted. Check the connection and retry.", style: .error)
            case "editTags": toasts.show("Tags could not be saved. Check the connection and retry.", style: .error)
            case "acquireAlbum": toasts.show("Could not save this album.", style: .error)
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
        case ("acquireAlbum", _): return "Saving this album…"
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
            guard self.core === core else { return nil }
            let id = (value["playlist"] as? [String: Any])?["id"] as? String ?? command["id"] as? String ?? ""
            changes.send(.playlists(id: id, deleted: command["op"] as? String == "delete"))
            if let warning = value["warning"] as? String, !warning.isEmpty {
                toasts.show(warning, style: .error)
            } else if (value["queued"] as? Int ?? 0) > 0 {
                changes.send(.management)
                toasts.show("Saving to your labels…", style: .info)
            } else {
                let message: String
                switch command["op"] as? String {
                case "create": message = "Label created"
                case "delete": message = "Label deleted"
                case "add": message = "Label added"
                default: message = "Label updated"
                }
                toasts.show(message, style: .success)
            }
            return value
        } catch {
            toasts.show("Label could not be updated. Refresh and try again.", style: .error)
            return nil
        }
    }

    func downloadsChanged() {
        downloadStates.refresh(core)
        changes.send(.downloads)
        guard let core, storageRead == nil else { return }
        // Avoid parsing the entire download catalog on every network progress tick.
        storageRead = Task {
            defer {
                storageRead = nil
                if self.core !== core { downloadsChanged() }
            }
            try? await Task.sleep(for: .seconds(2))
            let text = await Task.detached(priority: .utility) { try? core.storageStats() }.value
            guard !Task.isCancelled, self.core === core else { return }
            let bytes = decodeJSON(text ?? "{}")["readyBytes"] as? UInt64 ?? 0
            if bytes != storageBytes { storageBytes = bytes }
        }
    }

}
