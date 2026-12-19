import AVFoundation
import MediaPlayer
import Observation
import XCTest
@testable import ZayMusic
final class CoreTests: XCTestCase {
    func testPhoneStreamsMP4AndDownloadsRawOpus() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try NativeCore(server: "https://example.invalid", directory: root.path)
        let song = encodeJSON(["id": "song", "suffix": "opus"])
        for download in [false, true] {
            XCTAssertEqual(try core.mediaUrl(songJson: song, download: download),
                           "https://example.invalid/api/fetch/audio/song/original.mp4")
        }
        let plan = decodeJSON(try core.queueDownload(songJson: song))
        XCTAssertEqual(plan["url"] as? String, "https://example.invalid/rest/download?id=song")
        let native = encodeJSON(["id": "native", "suffix": "flac"])
        XCTAssertTrue(try core.mediaUrl(songJson: native, download: false).contains("format=raw"))
    }

    func testSharedQueueAcrossSwiftBoundary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try NativeCore(server: "https://example.invalid", directory: root.path)
        let result = try core.queueCommand(command: "{\"op\":\"set\",\"songs\":[{\"id\":\"fake\",\"title\":\"Fixture\"}]}")
        XCTAssertEqual((decodeJSON(result)["current"] as? [String: Any])?["id"] as? String, "fake")
        let stopped = decodeJSON(try core.queueCommand(command: "{\"op\":\"next\"}"))
        XCTAssertEqual(stopped["continue"] as? Bool, false)
    }
    func testPreviousRestartsAfterThreeSeconds() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try NativeCore(server: "https://example.invalid", directory: root.path)
        _ = try core.queueCommand(command: encodeJSON(["op": "set", "songs": [["id": "a", "title": "A"], ["id": "b", "title": "B"]], "index": 1]))
        let restart = decodeJSON(try core.queueCommand(command: encodeJSON(["op": "previous", "position": 5.0])))
        XCTAssertEqual(restart["restart"] as? Bool, true)
        XCTAssertEqual((restart["current"] as? [String: Any])?["id"] as? String, "b", "Restarting keeps the song")
        let back = decodeJSON(try core.queueCommand(command: encodeJSON(["op": "previous", "position": 1.0])))
        XCTAssertNotEqual(back["restart"] as? Bool, true)
        XCTAssertEqual((back["current"] as? [String: Any])?["id"] as? String, "a")
    }
    func testSavedPositionResumesOnlyTheSameTrack() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try NativeCore(server: "https://example.invalid", directory: root.path)
        let snapshot = decodeJSON(try core.queueCommand(command: encodeJSON(["op": "set", "songs": [["id": "a", "title": "A"], ["id": "b", "title": "B"]]])))
        let epoch = try XCTUnwrap(snapshot["playbackEpoch"] as? NSNumber).uint64Value
        try core.savePlaybackPosition(epoch: epoch, songId: "a", position: 42)
        try core.savePlaybackPosition(epoch: epoch &+ 1, songId: "a", position: 7)
        try core.savePlaybackPosition(epoch: epoch, songId: "b", position: 9)
        XCTAssertEqual((decodeJSON(try core.queueCommand(command: "{}"))["resumePosition"] as? NSNumber)?.doubleValue, 42, "Stale reports are ignored")
        let relaunched = try NativeCore(server: "https://example.invalid", directory: root.path)
        XCTAssertEqual((decodeJSON(try relaunched.queueCommand(command: "{}"))["resumePosition"] as? NSNumber)?.doubleValue, 42, "Launch restores the position")
        let next = decodeJSON(try relaunched.queueCommand(command: "{\"op\":\"next\"}"))
        XCTAssertEqual((next["resumePosition"] as? NSNumber)?.doubleValue ?? 0, 0, "A new track starts from the beginning")
    }
}

@MainActor
final class NativePlaybackTests: XCTestCase {
    func testOriginalLevelIgnoresLegacyMuteAndReplayGain() throws {
        let music = try preparedQueue()
        let core = try XCTUnwrap(music.core)
        try core.setVolume(volume: 0)
        let songs: [[String: Any]] = [
            ["id": "A", "title": "A", "replayGain": ["trackGain": -18.0]],
            ["id": "B", "title": "B", "replayGain": ["fallbackGain": -12.0, "baseGain": -2.0]],
            ["id": "C", "title": "C"],
        ]
        let snapshot = music.command(["op": "set", "songs": songs])
        XCTAssertEqual((snapshot["gain"] as? NSNumber)?.doubleValue, 0)
        music.rebuild(start: false, snapshot: snapshot)
        XCTAssertEqual(music.player.volume, 1)
        XCTAssertNil(try XCTUnwrap(music.player.currentItem).audioMix)

        try core.setVolume(volume: 1)
        music.refreshUpcoming()
        music.advance()
        XCTAssertEqual(music.current, "B")
        XCTAssertEqual(music.player.volume, 1)
        music.mediaServicesReset()
        XCTAssertEqual(music.current, "B")
        XCTAssertEqual(music.player.volume, 1)
        XCTAssertNil(try XCTUnwrap(music.player.currentItem).audioMix)
        music.advance()
        XCTAssertEqual(music.current, "C")
        XCTAssertEqual(music.player.volume, 1)
    }

    func testCompactOpusUsesTheLivePlaybackPathWithoutPlayingSound() async {
        let playable = await OfflineOpusItem.checkPlayback(Set(OpusPlaybackFormat.allCases))
        XCTAssertTrue(playable)
    }

    func testFailedPreloadUsesTheReplacementWithoutContactingTheServer() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try NativeCore(server: "https://example.invalid", directory: root.path)
        let song: [String: Any] = ["id": "saved", "suffix": "opus", "duration": 0.25]
        _ = try core.queueCommand(command: encodeJSON(["op": "set", "songs": [song]]))
        try core.setAutoplay(enabled: false)
        let music = Music()
        music.core = core
        music.rebuild(start: false, fallback: root.appendingPathComponent("retired.mp4"))
        let stale = try XCTUnwrap(music.player.currentItem)
        let source = root.appendingPathComponent("incoming")
        try OpusPlaybackProbe.sample.write(to: source)
        try core.registerDownload(songJson: encodeJSON(song), temporaryFile: source.path)
        music.wantsPlayback = true
        music.itemFailed(stale, error: CocoaError(.fileReadNoSuchFile))
        let replacement = try XCTUnwrap(music.player.currentItem as? OfflineOpusItem)
        XCTAssertEqual(replacement.file.pathExtension, "zopus")
        XCTAssertEqual(try Data(contentsOf: replacement.file), OpusPlaybackProbe.sample)
        music.pause()
    }

    private func preparedQueue() throws -> Music {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let core = try NativeCore(server: "https://example.invalid", directory: root.path)
        let songs = ["A", "B", "C", "D"].map { ["id": $0, "title": $0, "suffix": "wav"] }
        for song in songs {
            let path = root.appendingPathComponent(try XCTUnwrap(song["id"]))
            try silentWav().write(to: path)
            try core.registerDownload(songJson: encodeJSON(song), temporaryFile: path.path)
        }
        _ = try core.queueCommand(command: encodeJSON(["op": "set", "songs": songs]))
        try core.setAutoplay(enabled: false)
        let music = Music()
        music.core = core
        music.autoplay = false
        music.rebuild(start: false)
        music.refreshUpcoming()
        XCTAssertEqual(music.player.items().count, 3)
        return music
    }

    func testGaplessHandoffUpdatesTitleAndClockBeforeDelayedEnd() async throws {
        let music = try preparedQueue()
        let initial = music.player.items()
        let epoch = music.playbackEpoch
        let changed = expectation(description: "The current item observation updates the title")
        _ = withObservationTracking { music.current } onChange: { changed.fulfill() }
        music.player.advanceToNextItem()
        await fulfillment(of: [changed], timeout: 3)
        XCTAssertTrue(music.player.currentItem === initial[1])
        XCTAssertEqual(music.current, "B")
        XCTAssertEqual(music.playbackEpoch, epoch + 1)
        XCTAssertEqual(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "B")
        music.didFinish(initial[0])
        music.didFinish(initial[0])
        XCTAssertEqual(music.playbackEpoch, epoch + 1)
        XCTAssertEqual(music.player.items().count, 3)
        XCTAssertTrue(music.player.items()[1] === initial[2])
        music.player.advanceToNextItem()
        music.synchronizePlayback()
        XCTAssertEqual(music.current, "C")
        XCTAssertEqual(music.player.items().count, 2)
    }

    func testQuickManualSkipsPreservePreloadsAndIgnoreOldNotifications() throws {
        let music = try preparedQueue()
        let original = music.player.items()
        music.advance()
        XCTAssertTrue(music.player.currentItem === original[1])
        music.advance()
        XCTAssertTrue(music.player.currentItem === original[2])
        music.didFinish(original[0])
        music.didFinish(original[1])
        XCTAssertEqual(music.current, "C")
        XCTAssertFalse(music.playing)
        XCTAssertEqual(music.player.rate, 0)
        XCTAssertEqual(music.player.items().count, 2)
    }

    func testEarlyEndAndFailedPreloadCannotSkipTheNextSong() throws {
        let music = try preparedQueue()
        let first = try XCTUnwrap(music.player.currentItem)
        let broken = music.player.items()[1]
        music.itemFailed(broken, error: URLError(.cannotDecodeContentData))
        XCTAssertEqual(music.player.items().count, 1)
        music.didFinish(first)
        XCTAssertEqual(music.current, "A", "The first item's clock is still active")
        music.player.advanceToNextItem()
        music.synchronizePlayback()
        XCTAssertEqual(music.current, "B")
        XCTAssertNotNil(music.player.currentItem)
        XCTAssertFalse(music.player.currentItem === broken)
        music.didFinish(first)
        music.itemFailed(broken, error: URLError(.timedOut))
        XCTAssertEqual(music.current, "B")
    }

    func testReorderedQueueNeverLabelsTheWrongAudio() throws {
        let music = try preparedQueue()
        let original = music.player.items()
        // Simulate a changed plan that arrives before the prepared queue refresh.
        _ = try music.core?.queueCommand(command: encodeJSON(["op": "remove", "index": 1]))
        music.player.advanceToNextItem()
        music.synchronizePlayback()
        XCTAssertEqual(music.current, "C")
        XCTAssertNotNil(music.player.currentItem)
        XCTAssertFalse(music.player.currentItem === original[1])
        music.didFinish(original[0])
        XCTAssertEqual(music.current, "C")
        let epoch = music.playbackEpoch
        music.applyModes([:])
        XCTAssertEqual(music.playbackEpoch, epoch)
    }

    func testActualWaveTailAndNativeClockAgree() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: path) }
        let wave = silentWav(samples: 3 * 44_100, toneFrames: 44_100)
        try wave.write(to: path)
        let boundary = await PlaybackAudio.endTime(url: path, duration: 3)
        XCTAssertEqual(try XCTUnwrap(boundary), 1.2, accuracy: 0.01)
        let mismatched = await PlaybackAudio.endTime(url: path, duration: 7)
        XCTAssertNil(mismatched)
        XCTAssertEqual(try Data(contentsOf: path), wave)
    }

    func testRangedTailDecodesOnlyWithEnoughBytes() throws {
        let wave = silentWav(samples: 24 * 44_100, toneFrames: 21 * 44_100)
        let size = Int64(wave.count)
        let prefix = wave.prefix(PlaybackRanges.prefixSize)
        let length = PlaybackRanges.suffixSize(fileSize: size, duration: 24)
        let ranges = try XCTUnwrap(PlaybackRanges(size: size, prefix: prefix, suffix: wave.suffix(length)))
        let boundary = PlaybackAudio.endTime(ranges: ranges, duration: 24)
        XCTAssertEqual(try XCTUnwrap(boundary), 21.2, accuracy: 0.01)
        let incomplete = try XCTUnwrap(PlaybackRanges(size: size, prefix: prefix, suffix: wave.suffix(10)))
        XCTAssertNil(PlaybackAudio.endTime(ranges: incomplete, duration: 24))
    }

    func testNativeQueueAutoAdvancesAcrossPreparedItems() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try NativeCore(server: "https://example.invalid", directory: root.path)
        var songs: [[String: Any]] = []
        for (index, name) in ["A", "B", "C"].enumerated() {
            let path = root.appendingPathComponent(name)
            let compact = index == 1
            try (compact ? OpusPlaybackProbe.sample : silentWav()).write(to: path)
            songs.append(["id": name, "title": name, "duration": 0.25, "suffix": compact ? "opus" : "wav",
                          "replayGain": ["trackGain": -6.0 * Double(index)]])
        }
        for song in songs {
            let name = song["title"] as! String
            try core.registerDownload(songJson: encodeJSON(song), temporaryFile: root.appendingPathComponent(name).path)
            if name == "B" {
                let local = try core.mediaUrl(songJson: encodeJSON(song), download: false)
                XCTAssertTrue(local.hasPrefix("file:") && local.hasSuffix(".zopus"))
            }
        }
        _ = try core.queueCommand(command: encodeJSON(["op": "set", "songs": songs]))
        try core.setAutoplay(enabled: false)
        let music = Music()
        music.core = core
        let ended = expectation(description: "All three native items finish")
        func awaitStop() {
            let playing = withObservationTracking { music.playing } onChange: {
                Task { @MainActor in awaitStop() }
            }
            if !playing { ended.fulfill() }
        }
        music.rebuild()
        XCTAssertTrue(music.playing)
        awaitStop()
        await fulfillment(of: [ended], timeout: 15)
        let result = decodeJSON(try core.queueCommand(command: "{}"))
        let state = result["state"] as? [String: Any]
        XCTAssertEqual(state?["index"] as? Int, 2)
        XCTAssertEqual(music.current, "C")
        XCTAssertFalse(music.playing)
        XCTAssertEqual(music.elapsed, music.duration, accuracy: 0.01)
        XCTAssertEqual(music.progressFraction, 1)
        // History must come from the actual AVQueuePlayer end events, including short items.
        var recents: [[String: Any]] = []
        for _ in 0..<50 {
            recents = try JSONSerialization.jsonObject(with: Data(core.recentSongs().utf8)) as! [[String: Any]]
            if recents.count == 3 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(recents.compactMap { $0["id"] as? String }, ["C", "B", "A"])
        XCTAssertEqual(music.player.volume, 1, "Auto-advance must ignore the last song’s −12 dB tag")
    }
    private func silentWav(samples: UInt32 = 11025, toneFrames: UInt32 = 0) -> Data {
        var data = Data()
        func text(_ value: String) { data.append(contentsOf: value.utf8) }
        func number<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        text("RIFF"); number(UInt32(36 + samples * 2)); text("WAVEfmt ")
        number(UInt32(16)); number(UInt16(1)); number(UInt16(1))
        number(UInt32(44100)); number(UInt32(88200)); number(UInt16(2)); number(UInt16(16))
        text("data"); number(samples * 2)
        for frame in 0..<toneFrames {
            number(Int16(8_000 * sin(Double(frame) * 440 * 2 * .pi / 44_100)))
        }
        data.append(Data(repeating: 0, count: Int(samples - toneFrames) * 2))
        return data
    }
}

final class NativeHelperTests: XCTestCase {
}

@MainActor
final class NativeCatalogTests: XCTestCase {
    private func makeMusic() throws -> (Music, NativeCore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let core = try NativeCore(server: "https://example.invalid", directory: root.path)
        try core.setAutoplay(enabled: false)
        let music = Music()
        music.core = core
        return (music, core)
    }
    private func queueIds(_ core: NativeCore) throws -> [String] {
        let state = decodeJSON(try core.queueCommand(command: "{}"))["state"] as? [String: Any]
        return (state?["queue"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
    }
    func testLateReleasesRespectFollowChangesAndSyncWithoutReloading() throws {
        let (music, _) = try makeMusic()
        let ref = try XCTUnwrap(CollectionRef(kind: "artists", row: [
            "id": "ytartist:UCfixture", "name": "Artist", "remote": true
        ]))
        let catalog = Catalog(collection: ref)
        catalog.connect(to: music)
        catalog.apply(["context": ref.seed])
        music.changes.send(.library(id: ref.id, kind: "artists", saved: true))
        XCTAssertTrue(present(catalog.context["starred"]))
        music.changes.send(.tags(artists: nil))
        catalog.apply(["context": ref.seed, "extra": ["artistAlbums": [["id": "album"]]]])
        XCTAssertTrue(present(catalog.context["starred"]))
        XCTAssertEqual(catalog.artistAlbums.count, 1)
        let stale = catalog.context
        music.changes.send(.tags(artists: []))
        XCTAssertFalse(present(catalog.context["starred"]))
        catalog.apply(["context": stale])
        XCTAssertFalse(present(catalog.context["starred"]))
        music.changes.send(.tags(artists: [ref.id]))
        XCTAssertTrue(present(catalog.context["starred"]))
        XCTAssertFalse(catalog.loading)
    }
    func testMixedSearchSelectionQueuesOnlyItsSongs() async throws {
        let (music, core) = try makeMusic()
        let rows: [[String: Any]] = [["id": "s1", "title": "One"], ["id": "s2", "title": "Two"],
                                    ["id": "al", "title": "Album", "browseKind": "albums"],
                                    ["id": "ar", "title": "Artist", "browseKind": "artists"]]
        music.playRows(rows, sections: [0..<2, 2..<3, 3..<4], at: 1, context: [:])
        await music.playbackTask?.value
        XCTAssertEqual(try queueIds(core), ["s1", "s2"])
        XCTAssertEqual(music.currentSong["id"] as? String, "s2")
        XCTAssertEqual(downloadableRows(rows).count, 2, "Album and artist rows must never be downloaded as songs")
        music.pause()
    }
    func testTabStacksSurviveSwitchingAndReselectPopsToRoot() throws {
        let router = Router()
        let collection = try XCTUnwrap(CollectionRef(kind: "artists", row: ["id": "ar", "name": "Artist"]))
        let screen = Catalog(collection: collection)
        XCTAssertEqual(screen.title, "Artist")
        XCTAssertEqual(screen.kind, "songs", "An artist page's primary rows are popular songs")
        router.open(.page("Downloads"))
        router.select(.search)
        router.showsPlayer = true
        router.showsQueue = true
        router.open(.collection(collection))
        XCTAssertFalse(router.showsPlayer)
        XCTAssertFalse(router.showsQueue)
        XCTAssertEqual(router.searchPath, [.collection(collection)])
        router.select(.home)
        XCTAssertEqual(router.homePath, [.page("Downloads")])
        router.select(.search)
        XCTAssertEqual(router.searchPath, [.collection(collection)])
        router.select(.search)
        XCTAssertTrue(router.searchPath.isEmpty)
        XCTAssertEqual(router.homePath, [.page("Downloads")])
    }
    func testDeletingPlaylistRemovesItsDestinationsOnEveryTab() throws {
        let router = Router()
        let original = try XCTUnwrap(CollectionRef(kind: "playlists", row: ["id": "p", "name": "Original"]))
        let renamed = try XCTUnwrap(CollectionRef(kind: "playlists", row: ["id": "p", "name": "Renamed"]))
        XCTAssertEqual(original, renamed)
        router.homePath = [.page("Downloads"), .collection(original), .page("Albums")]
        router.libraryPath = [.page("Playlists"), .collection(renamed)]
        router.searchPath = [.page("Liked Songs"), .labelMix([original, renamed])]
        router.playlistDeleted("p")
        XCTAssertEqual(router.homePath, [.page("Downloads")])
        XCTAssertEqual(router.libraryPath, [.page("Playlists")])
        XCTAssertEqual(router.searchPath, [.page("Liked Songs")])
    }
    func testQueueEditsLeaveTheVisibleCatalogUntouched() throws {
        let (music, core) = try makeMusic()
        _ = try core.queueCommand(command: encodeJSON(["op": "set", "songs": [["id": "a", "title": "A"], ["id": "b", "title": "B"], ["id": "c", "title": "C"]]]))
        let catalog = Catalog(page: "Albums")
        catalog.connect(to: music)
        catalog.apply(["kind": "albums", "rows": [["id": "album", "name": "Album"]]])
        let row: [String: Any] = ["id": "b", "queueLane": "main", "queueIndex": 1]
        music.removeQueueRow(try XCTUnwrap(QueueLayout(rows: [row]).main.first), song: row)
        XCTAssertEqual(try queueIds(core), ["a", "c"])
        XCTAssertEqual(catalog.title, "Albums")
        XCTAssertEqual(catalog.rows.first?["id"] as? String, "album")
    }
    func testTrackTapsKeepShuffleExceptAlbums() async throws {
        let (music, core) = try makeMusic()
        let songs: [[String: Any]] = (1...4).map { ["id": "s\($0)", "title": "S\($0)"] }
        _ = try core.queueCommand(command: encodeJSON(["op": "set", "songs": songs]))
        _ = music.command(["op": "shuffle"])
        XCTAssertTrue(music.shuffleOn)
        music.playRows(songs, sections: [], at: 2, context: [:])
        await music.playbackTask?.value
        XCTAssertTrue(music.shuffleOn, "Home and search taps keep the listener's shuffle")
        XCTAssertEqual(music.currentSong["id"] as? String, "s3")
        music.playRows(songs, sections: [], at: 0, context: ["kind": "albums", "id": "fake-album", "name": "Fake album"])
        await music.playbackTask?.value
        XCTAssertFalse(music.shuffleOn, "Albums play in order")
        XCTAssertEqual(try queueIds(core), ["s1", "s2", "s3", "s4"])
        XCTAssertEqual(music.currentSong["id"] as? String, "s1")
        music.pause()
    }
    func testLikesRefreshTheCurrentSongInPlace() throws {
        let (music, core) = try makeMusic()
        _ = try core.queueCommand(command: encodeJSON(["op": "set", "songs": [["id": "a", "title": "A"]]]))
        music.currentSong = ["id": "a", "title": "A"]
        music.refreshCurrentMetadata("a", patch: ["starred": "saved", "title": "Renamed"])
        XCTAssertTrue(present(music.currentSong["starred"]))
        XCTAssertEqual(music.current, "Renamed")
        XCTAssertNil(music.player.currentItem, "Metadata refreshes never rebuild audio")
        music.refreshCurrentMetadata("a", patch: ["starred": nil])
        XCTAssertFalse(present(music.currentSong["starred"]))
    }
    func testInterruptionsResumeOnlyWhenPlayingAndAllowed() throws {
        let (music, _) = try makeMusic()
        music.interruption(began: true, shouldResume: false)
        XCTAssertFalse(music.resumeAfterInterruption, "An idle player ignores stale interruptions")
        music.playing = true; music.wantsPlayback = true
        music.interruption(began: true, shouldResume: false)
        XCTAssertFalse(music.playing)
        XCTAssertTrue(music.resumeAfterInterruption)
        music.interruption(began: false, shouldResume: false)
        XCTAssertFalse(music.wantsPlayback, "Without shouldResume the user restarts playback")
        XCTAssertFalse(music.resumeAfterInterruption)
    }
    func testMediaServicesResetRecreatesThePlayerAndRemainsPaused() throws {
        let (music, _) = try makeMusic()
        let previousPlayer = music.player
        music.mediaServicesReset()
        XCTAssertFalse(music.player === previousPlayer)
        XCTAssertFalse(music.playing)
        XCTAssertFalse(music.wantsPlayback)
        XCTAssertNotNil(music.timeObserver)
    }
}
