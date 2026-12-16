import Foundation

@main
struct NativeSwiftCheck {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try NativeCore(server: "https://example.invalid", directory: root.path)
        // The same silent asset is probed on the iPhone before replacing a
        // playable copy. Verify the Swift bridge, whole duration and byte ranges.
        let opus = root.appendingPathComponent("probe.zopus")
        try OpusPlaybackProbe.sample.write(to: opus)
        let audio = try OpusAudio(path: opus.path)
        precondition(audio.contentLength() == 58 + 12_000 * 8)
        let wave = try audio.read(offset: 0, length: 128 * 1024)
        precondition(wave.count == audio.contentLength() && wave.prefix(4) == Data("RIFF".utf8))
        let unaligned = try audio.read(offset: 55, length: 123)
        precondition(unaligned == wave[55..<178])
        let tail = try audio.read(offset: audio.contentLength() - 7, length: 1024)
        precondition(tail == wave.suffix(7))
        let long = root.appendingPathComponent("probe.caf.zopus")
        try OpusPlaybackProbe.sample.write(to: long)
        let cafAudio = try OpusAudio(path: long.path)
        let caf = try cafAudio.read(offset: 0, length: 128 * 1024)
        precondition(caf.count == 68 + 12_000 * 8 && caf.prefix(4) == Data("caff".utf8))
        precondition(caf.dropFirst(68) == wave.dropFirst(58))
        print("Both Opus playback probes decoded identical samples through the Swift bridge")
        let initial = decodeJSON(try core.queueCommand(command: encodeJSON([
            "op": "set", "songs": [["id": "fake-a", "title": "First"], ["id": "fake-b", "title": "Second"]]
        ])))
        precondition((initial["current"] as? [String: Any])?["id"] as? String == "fake-a")
        let next = decodeJSON(try core.queueCommand(command: "{\"op\":\"next\"}"))
        precondition((next["current"] as? [String: Any])?["id"] as? String == "fake-b")
        let stopped = decodeJSON(try core.queueCommand(command: "{\"op\":\"next\"}"))
        precondition(stopped["continue"] as? Bool == false)
        try core.setAutoplay(enabled: false)
        let radio = try core.ensureRadio()
        precondition(radio == false)
        let shuffle = decodeJSON(try core.startShuffle(songsJson: encodeJSON([["id": "fake-a", "title": "First"], ["id": "fake-b", "title": "Second"]]), density: "off"))
        let snapshot = decodeJSON(try core.queueCommand(command: "{}"))
        precondition(shuffle["applied"] as? Bool == true)
        precondition(shuffle["generation"] as? UInt64 == snapshot["generation"] as? UInt64)
        precondition(snapshot["autoplay"] as? Bool == false)
        let pending = core.beginPlaybackRequest()
        let latest = core.beginPlaybackRequest()
        let tap = encodeJSON(["op": "tap", "index": 1, "songs": [["id": "first", "title": "First"],
                                                                   ["id": "last", "title": "Last"]]])
        let selected = decodeJSON(try core.playRequest(request: latest, command: tap))
        precondition((selected["current"] as? [String: Any])?["id"] as? String == "last")
        precondition((selected["state"] as? [String: Any])?["queue"] == nil)
        do {
            _ = try core.playRequest(request: pending, command: tap)
            preconditionFailure("An older tap must never replace a newer queue")
        } catch {}
        let fullState = decodeJSON(try core.queueCommand(command: "{}"))["state"] as! [String: Any]
        precondition((fullState["queue"] as! [[String: Any]]).compactMap { $0["id"] as? String } == ["first", "last"])
        let metadata = encodeJSON(["id": "offline", "title": "Offline", "suffix": "wav"])
        let plan = decodeJSON(try core.queueDownload(songJson: metadata))
        let ticket = plan["ticket"] as! UInt64
        let began = try core.beginDownload(id: "offline", ticket: ticket, taskKey: "ios:fixture")
        precondition(began)
        let file = root.appendingPathComponent("temporary.wav")
        try Data([0, 1, 2, 3]).write(to: file)
        try core.completeDownload(id: "offline", ticket: ticket, temporaryFile: file.path)
        let offlineURL = try core.mediaUrl(songJson: metadata, download: false)
        precondition(offlineURL.hasPrefix("file:"))
        let stats = decodeJSON(try core.storageStats())
        precondition(stats["readyBytes"] as? UInt64 == 4)
        // Exercise the phone's cleanup against real files, including a saved
        // song that shares the same source playlist as the streaming track.
        let later = encodeJSON(["id": "later", "title": "Later", "suffix": "wav"])
        try core.registerDownload(songJson: later, temporaryFile: file.path)
        let laterURL = try core.mediaUrl(songJson: later, download: false)
        let library = OfflineLibrary([
            "revision": "cleanup", "removed": [String](),
            "songs": [["id": "offline"], ["id": "later"]],
            "labels": [["name": "Listen (M)", "songIds": ["offline", "later"]],
                       ["name": "Main", "songIds": ["offline"]]],
            "listenLater": ["streamOnlyIds": ["later"], "items": [["id": "later"]], "videos": [:]]
        ])!
        let marks = downloadMarks(decodeJSON(try core.downloadStates(songIdsJson: "[]")))
        precondition(marks["later"]?.ready == true && laterURL.hasPrefix("file:"))
        for id in library.obsoleteDownloads(in: marks) { try core.deleteDownload(id: id) }
        precondition(!FileManager.default.fileExists(atPath: URL(string: laterURL)!.path))
        precondition(FileManager.default.fileExists(atPath: URL(string: offlineURL)!.path))
        let remaining = decodeJSON(try core.storageStats())
        precondition(remaining["readyBytes"] as? UInt64 == 4 && remaining["readyCount"] as? Int == 1)
        let streamingURL = try core.mediaUrl(songJson: later, download: false)
        precondition(streamingURL.hasPrefix("https:"))
        try core.deleteDownload(id: "offline")
        let server = ProcessInfo.processInfo.environment["NATIVE_FIXTURE_URL"]!
        try checkSongRadio(NativeCore(server: server, directory: root.appendingPathComponent("song-radio").path))
        try checkArtistRadio(NativeCore(server: server, directory: root.appendingPathComponent("radio").path))
        try checkPreviewUndo(NativeCore(server: server, directory: root.appendingPathComponent("label-undo").path))
        let playlists = try NativeCore(server: server, directory: root.appendingPathComponent("playlists").path)
        try checkSearch(playlists)
        func edit(_ command: [String: Any]) throws -> [String: Any] { decodeJSON(try playlists.playlistCommand(command: encodeJSON(command))) }
        let created = try edit(["op": "create", "name": "Swift fixture", "songs": [["id": "fixture-1"], ["id": "fixture-2"], ["id": "fixture-3"]]])
        let id = (created["playlist"] as! [String: Any])["id"] as! String
        _ = try edit(["op": "move", "id": id, "from": 2, "to": 0, "songId": "fixture-3"])
        _ = try edit(["op": "rename", "id": id, "name": "Renamed fixture"])
        let collection = decodeJSON(try playlists.openCollection(kind: "playlists", id: id))
        let rows = collection["rows"] as! [[String: Any]]
        precondition(rows.map { $0["id"] as! String } == ["fixture-3", "fixture-1", "fixture-2"])
        precondition(rows[0]["playlistIndex"] as? Int == 0)
        precondition(collection["title"] as? String == "Renamed fixture")
        _ = try edit(["op": "remove", "id": id, "index": 1, "songId": "fixture-1"])
        let add: [String: Any] = ["op": "labelAdd", "id": id, "songs": [["id": "fixture-4"]]]
        let added = try edit(add)
        let replay = try edit(add)
        precondition(added["added"] as? Int == 1 && replay["added"] as? Int == 0)
        let membership = decodeJSON(try playlists.api(service: "fetch", endpoint: "library/label-membership",
                                                       method: "POST", parameters: encodeJSON(["songIds": ["fixture-4"]])))
        let matches = (membership["playlists"] as? [[String: Any]])?.first { $0["id"] as? String == id }
        precondition(matches?["matchedIds"] as? [String] == ["fixture-4"])
        let removed = try edit(["op": "labelRemove", "id": id, "songIds": ["fixture-4"]])
        precondition((removed["removed"] as? [[String: Any]])?.first?["index"] as? Int == 2)
        _ = try edit(["op": "delete", "id": id])
        let listing = decodeJSON(try playlists.browse(page: "Playlists", query: ""))["rows"] as! [[String: Any]]
        precondition(!listing.contains { $0["id"] as? String == id })
        let cover = try playlists.artwork(itemJson: encodeJSON(["id": "fixture-1", "coverArt": "al-fixture-1"]), size: 96)
        precondition(cover.starts(with: [0x89, 0x50, 0x4E, 0x47]), "Artwork must arrive as encoded image bytes")
        do {
            _ = try playlists.artwork(itemJson: encodeJSON(["id": "no-art", "title": "No art"]), size: 96)
            preconditionFailure("Rows without art must fall back to the placeholder")
        } catch {}
        let historySnapshot = decodeJSON(try playlists.queueCommand(command: encodeJSON(["op": "set", "songs": [["id": "fixture-1", "title": "Fixture song 1", "duration": 60]]])))
        let epoch = (historySnapshot["playbackEpoch"] as! NSNumber).uint64Value
        try playlists.playbackProgress(epoch: epoch, songId: "fixture-1", position: 0, duration: 60, playing: true)
        var recent: [[String: Any]] = []
        for _ in 0..<100 {
            recent = try JSONSerialization.jsonObject(with: Data(playlists.recentSongs().utf8)) as! [[String: Any]]
            if !recent.isEmpty { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        precondition(recent.first?["id"] as? String == "fixture-1", "Listening history must cross the Swift boundary")
        print("Swift → UniFFI → Rust queue, song and artist radio, playback settings, offline catalog, search, playlist HTTP, artwork and listening history integration passed")
    }

    static func checkSongRadio(_ core: NativeCore) throws {
        try core.setAutoplay(enabled: false)
        for id in ["fixture-1", "yt:fixtureNew1"] {
            let seed = ["id": id, "title": "Fixture song 1", "artist": "ZayMusic"]
            let before = decodeJSON(try core.queueCommand(command: encodeJSON([
                "op": "set", "songs": [seed, ["id": "old", "title": "Previous queue"]]
            ])))
            let epoch = (before["playbackEpoch"] as! NSNumber).uint64Value
            try core.savePlaybackPosition(epoch: epoch, songId: id, position: 42)
            let request = songRadioRequest(seed)!
            var command = request.selection
            command["context"] = request.context
            let snapshot = decodeJSON(try core.playRequest(request: core.beginPlaybackRequest(), command: encodeJSON(command)))
            precondition(PlaybackMode(snapshot["context"] as! [String: Any]) == .songRadio)
            precondition((snapshot["current"] as? [String: Any])?["id"] as? String == id)
            precondition(snapshot["resumePosition"] as? Double == 42)
            let loaded = try core.ensureRadio()
            let queue = decodeJSON(try core.browse(page: "Queue", query: ""))["rows"] as! [[String: Any]]
            precondition(loaded && queue.compactMap { $0["id"] as? String } ==
                         ["yt:fixtureRad3", "yt:fixtureRad1", "yt:fixtureRad2"])
            let next = decodeJSON(try core.queueCommand(command: encodeJSON(["op": "next"])))
            precondition((next["current"] as? [String: Any])?["id"] as? String == "yt:fixtureRad3")
            precondition(next["resumePosition"] as? Double == 0 && next["autoplay"] as? Bool == false)
            let refilled = try core.ensureRadio()
            let upcoming = decodeJSON(try core.browse(page: "Queue", query: ""))["rows"] as! [[String: Any]]
            precondition(refilled && upcoming.compactMap { $0["id"] as? String } ==
                         ["yt:fixtureRad1", "yt:fixtureRad2", "yt:fixtureRad5", "yt:fixtureRad4"])
        }
    }

    static func checkArtistRadio(_ core: NativeCore) throws {
        let context = ["id": "ytartist:UC" + String(repeating: "a", count: 22), "name": "ZayMusic"]
        func start(_ action: ArtistRadioAction) throws -> [String: Any] {
            let request = artistRadioRequest(action, context: context, title: "ZayMusic", popular: [], fallback: [])!
            var selection = request.selection
            selection["context"] = request.context
            return decodeJSON(try core.playRequest(request: core.beginPlaybackRequest(), command: encodeJSON(selection)))
        }

        // A fresh install can start a station before the artist's songs arrive.
        try core.setAutoplay(enabled: false)
        let station = try start(.artistRadio)
        precondition(ArtistRadioAction(context: station["context"] as! [String: Any]) == .artistRadio)
        precondition((station["current"] as? [String: Any])?["id"] as? String == "yt:fixtureRad1")
        let empty = try start(.libraryShuffle)
        precondition(empty["emptyLibrary"] as? Bool == true)
        let unchanged = decodeJSON(try core.queueCommand(command: "{}"))
        precondition((unchanged["current"] as? [String: Any])?["id"] as? String == "yt:fixtureRad1")

        try core.cacheLibrary(snapshotJson: encodeJSON([
            "labels": [], "albums": [], "artists": [], "removed": [],
            "listenLater": ["streamOnlyIds": ["stream"]],
            "songs": [["id": "saved", "artist": "ZayMusic", "title": "Owned song"],
                      ["id": "stream", "artist": "ZayMusic", "title": "Stream only"],
                      ["id": "other", "artist": "Similar artist", "title": "Other song"]]
        ] as [String: Any]))
        try core.setAutoplay(enabled: true)
        let shuffle = try start(.libraryShuffle)
        precondition(ArtistRadioAction(context: shuffle["context"] as! [String: Any]) == .libraryShuffle)
        precondition((shuffle["current"] as? [String: Any])?["id"] as? String == "saved")
        let extended = try core.ensureRadio()
        let end = decodeJSON(try core.queueCommand(command: encodeJSON(["op": "next"])))
        precondition(!extended && end["continue"] as? Bool == false && end["autoplay"] as? Bool == true)
    }

    static func checkPreviewUndo(_ core: NativeCore) throws {
        let preview = "yt:fixtureHCs2", label = "fixture-playlist", saved = "fixture-4"
        var outbox = LabelOutbox()
        let undo = outbox.enqueue(kind: .remove, playlistID: label, songIDs: [preview], selectionKey: [preview])
        func membership() throws -> LabelMembershipRead {
            let request = encodeJSON(["songIds": [saved, "fixture-3"]])
            let text = try core.api(service: "fetch", endpoint: "library/label-membership", method: "POST", parameters: request)
            return LabelMembershipRead(decodeJSON(text), previous: [preview: saved])!
        }
        let before = try membership()
        precondition(before.removal(of: preview, from: label) == .waiting)
        // The background save has now put the indexed song in this exact label.
        _ = try core.playlistCommand(command: encodeJSON(["op": "labelAdd", "id": label, "songs": [["id": saved]]]))
        let arrived = try membership()
        guard case .remove(let id) = arrived.removal(of: preview, from: label) else { preconditionFailure("Missing label target") }
        outbox.resolveRemoval(id: undo.id, libraryID: id)
        let write = outbox.head!
        _ = try core.playlistCommand(command: encodeJSON(["op": "labelRemove", "id": write.playlistID, "songIds": write.songIDs]))
        let after = try membership()
        let row = after.playlists.first { $0["id"] as? String == label }
        precondition(row?["matchedIds"] as? [String] == ["fixture-3"], "Uncheck removes only the selected recording")
    }

    static func checkSearch(_ core: NativeCore) throws {
        var slow = SearchProgress()
        let cold = "Late ranking"
        slow.receive(decodeJSON(try core.browse(page: "New music", query: cold)), local: false)
        let provisional = slow.snapshot(query: cold)["rows"] as! [[String: Any]]
        precondition(slow.orderPending && provisional.first?["id"] as? String == "yt:fixtureNew1")
        let completed = slow.finishOrder(query: cold) { try? core.browse(page: "New music", query: cold) }
        let ranked = completed?["rows"] as? [[String: Any]]
        precondition(!slow.orderPending && ranked?.first?["id"] as? String == "ytartist:UCfixture")
        var progress = SearchProgress()
        let query = "ZayMusic"
        for page in ["Search", "New music"] {
            progress.receive(decodeJSON(try core.browse(page: page, query: query)), local: page == "Search")
        }
        let rows = progress.snapshot(query: query)["rows"] as! [[String: Any]]
        precondition(rows.compactMap { $0["id"] as? String } == ["ytartist:UCfixture", "MPREfixture", "yt:fixtureNew1"])
        let entries = CatalogRow.entries(rows, kind: "songs")
        precondition(entries.map(\.id.kind) == ["artists", "newAlbums", "songs"])
        let id = entries[0].id.item
        let cached = decodeJSON(try core.cachedCollection(kind: "artistPage", id: id))
        precondition(cached["preview"] as? Bool == true)
        let page = decodeJSON(try core.artistOverview(id: id))
        let tracks = page["topSongs"] as! [[String: Any]]
        precondition(tracks.first?["id"] as? String == "yt:fixtureNew1", "An artist can be opened before following")
        precondition(tracks.count == 5 && page["hasMore"] as? Bool == true)
        let releases = decodeJSON(try core.artistDiscography(id: id))
        let visible = ArtistPageStage.expanded.collection(releases) { [] }
        precondition(ArtistPageStage.needsPopular(visible))
        precondition((visible["rows"] as! [[String: Any]]).count == 5)
        precondition((visible["singles"] as! [[String: Any]]).count == 15)
        let full = decodeJSON(try core.artistPopular(id: id))
        let loaded = ArtistPageStage.expanded.collection(full) { fatalError("Unexpected library read") }
        let extra = loaded["extra"] as! [String: Any]
        precondition(extra["artistReleasesPending"] as? Bool == false)
        precondition((extra["artistSongs"] as! [[String: Any]]).count == 9)
        for (shelf, count, last, tracks) in [("artistAlbums", 12, "MPREalbum12", 3), ("artistSingles", 15, "MPREsingle15", 1)] {
            let releases = CatalogRow.entries(extra[shelf] as! [[String: Any]], kind: "albums")
            precondition(releases.count == count && releases.allSatisfy { $0.id.kind == "newAlbums" })
            let release = releases.last!
            precondition(release.id.item == last)
            let opened = decodeJSON(try core.openCollection(kind: release.id.kind, id: release.id.item))
            precondition(opened["title"] as? String == rowTitle(release.value))
            precondition((opened["rows"] as! [[String: Any]]).count == tracks)
        }
        let reopened = decodeJSON(try core.cachedCollection(kind: "artistPage", id: id))
        precondition((reopened["singles"] as! [[String: Any]]).count == 15, "The complete page is available offline")
        let edit = encodeJSON(["op": "labelAdd", "id": "fixture-playlist", "songs": [tracks[0]]])
        let saved = decodeJSON(try core.playlistCommand(command: edit))
        precondition(saved["queued"] as? Int == 1 && saved["added"] as? Int == 0,
                     "Labeling a discovery song still queues a background save")

        let detailQuery = "huis clos memodemo"
        var detailsProgress = SearchProgress()
        for page in ["Search", "New music"] {
            detailsProgress.receive(decodeJSON(try core.browse(page: page, query: detailQuery)), local: page == "Search")
        }
        let detailRows = detailsProgress.snapshot(query: detailQuery)["rows"] as! [[String: Any]]
        precondition(detailRows.compactMap { $0["id"] as? String } == ["yt:fixtureHCv1", "yt:fixtureHCs2"],
                     "Keep the video and the album track in the provider's order")
        let videoDetails = SearchTrackDetails(song: detailRows[0])
        precondition(videoDetails.summary == "YouTube video · 3:20" && videoDetails.credits == "MEMODEMO")
        let songDetails = SearchTrackDetails(song: detailRows[1])
        precondition(songDetails.summary == "YouTube Music song · 3:20" && songDetails.credits == "MEMODEMO · METRO JAMMERS")
    }
}
