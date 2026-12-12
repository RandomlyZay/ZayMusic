import XCTest

final class Screenshots: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }
    func capture(_ name: String, app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "native-\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }
    func select(_ tab: String, title: String, app: XCUIApplication) {
        let button = app.tabBars.buttons[tab]
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        XCTAssertTrue(button.isHittable, "The mini player must not cover the tab bar")
        button.tap()
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10))
        let settled = NSPredicate(format: "selected == true")
        expectation(for: settled, evaluatedWith: button)
        waitForExpectations(timeout: 10)
    }
    /// The loopback fixture server's richer management data (`--management-fixtures`) is optional;
    /// set TEST_RUNNER_ZAY_MANAGEMENT_FIXTURES=1 when CI starts the server with that flag.
    var managementFixtures: Bool { ProcessInfo.processInfo.environment["ZAY_MANAGEMENT_FIXTURES"] == "1" }
    func launchFixtures() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--fixtures"]
        app.launchEnvironment["ZAY_FIXTURE_SERVER"] = "http://127.0.0.1:18765"
        app.launch()
        return app
    }
    /// Lists and forms are lazy. Use small scrolls in both directions instead of
    /// assuming off-screen rows already exist in the accessibility hierarchy.
    func reveal(_ element: XCUIElement, app: XCUIApplication) {
        // Rows being re-created (e.g. after a badge update) briefly have no frame; asking
        // hittability then fails the test outright, so require an on-screen frame first.
        func visible() -> Bool {
            guard element.exists else { return false }
            let frame = element.frame
            return !frame.isEmpty && app.windows.firstMatch.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) && element.isHittable
        }
        for upward in [true, false] {
            for _ in 0..<10 {
                if visible() { return }
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: upward ? 0.72 : 0.4))
                let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: upward ? 0.4 : 0.72))
                start.press(forDuration: 0.05, thenDragTo: end)
            }
        }
        XCTAssertTrue(element.waitForExistence(timeout: 2) && visible(), "The native control must be visible after scrolling")
    }
    func tapBack(to title: String, app: XCUIApplication) {
        let back = app.navigationBars.buttons.matching(NSPredicate(format: "label == %@ OR label == %@", title, "Back")).firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 10), "A pushed screen must offer system Back")
        back.tap()
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10))
    }
    func openSettings(app: XCUIApplication) {
        selectHome(app)
        let gear = app.navigationBars.buttons["open-settings"]
        XCTAssertTrue(gear.waitForExistence(timeout: 10))
        gear.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
    }
    /// Home's title is a greeting by time of day, so match any of the three instead of a fixed title.
    let homeGreetings = ["Good morning", "Good afternoon", "Good evening"]
    func homeBar(_ app: XCUIApplication) -> XCUIElement {
        app.navigationBars.matching(NSPredicate(format: "identifier IN %@", homeGreetings)).firstMatch
    }
    func selectHome(_ app: XCUIApplication) {
        let button = app.tabBars.buttons["Home"]
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        XCTAssertTrue(button.isHittable, "The mini player must not cover the tab bar")
        button.tap()
        XCTAssertTrue(homeBar(app).waitForExistence(timeout: 10), "Home greets by time of day")
        let settled = NSPredicate(format: "selected == true")
        expectation(for: settled, evaluatedWith: button)
        waitForExpectations(timeout: 10)
    }
    func tapBackToHome(_ app: XCUIApplication) {
        let back = app.navigationBars.buttons.firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 10), "A pushed screen must offer system Back")
        back.tap()
        XCTAssertTrue(homeBar(app).waitForExistence(timeout: 10))
    }
    func openQueueSheet(app: XCUIApplication) {
        let miniPlayer = app.buttons["mini-player"]
        XCTAssertTrue(miniPlayer.waitForExistence(timeout: 10))
        miniPlayer.tap()
        let queue = app.buttons["open-queue"]
        XCTAssertTrue(queue.waitForExistence(timeout: 10))
        queue.tap()
        XCTAssertTrue(app.navigationBars["Play queue"].waitForExistence(timeout: 10))
    }
    func testCollectionNavigationAndSearch() {
        let app = launchFixtures()
        selectHome(app)
        let shortcut = app.buttons["shortcut-fixture-album-1"]
        XCTAssertTrue(shortcut.waitForExistence(timeout: 10), "Home must offer recent collection shortcuts")
        XCTAssertTrue(app.buttons["shortcut-play-fixture-album-1"].exists, "Home tiles play without opening")
        shortcut.tap()
        XCTAssertTrue(app.navigationBars["Fixture album 1"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["row-fixture-1"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["album-save"].exists, "Albums offer Save to Your Library")
        capture("AlbumCollection", app: app)
        tapBackToHome(app)
        reveal(app.buttons["row-fixture-1"], app: app)

        select("Library", title: "Your Library", app: app)
        app.buttons["Artists"].tap()
        let artist = app.buttons["library-item-fixture-artist"]
        reveal(artist, app: app)
        artist.tap()
        XCTAssertTrue(app.navigationBars["ZayMusic"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["artist-follow"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["collection-play"].exists)
        capture("ArtistCollection", app: app)
        let seeMore = app.buttons["See more popular songs"]
        reveal(seeMore, app: app)
        seeMore.tap()
        reveal(app.buttons["row-fixture-6"], app: app)
        let album = app.buttons["card-fixture-album-1"]
        reveal(album, app: app)
        album.tap()
        XCTAssertTrue(app.navigationBars["Fixture album 1"].waitForExistence(timeout: 10))
        tapBack(to: "ZayMusic", app: app)
        XCTAssertTrue(app.navigationBars["ZayMusic"].waitForExistence(timeout: 10))
        tapBack(to: "Your Library", app: app)
        let artistRow = app.buttons["library-item-fixture-artist"]
        reveal(artistRow, app: app)
        artistRow.press(forDuration: 1.5)
        XCTAssertTrue(app.buttons["Unfollow"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Add to queue"].exists, "Queues the artist's songs")
        XCTAssertFalse(app.buttons["Label all songs"].exists, "Only albums and labels offer bulk labeling")
        capture("ArtistMenu", app: app)
        app.buttons["Unfollow"].tap()

        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: artistRow)
        waitForExpectations(timeout: 10)
        select("Search", title: "Search", app: app)
        let field = app.searchFields["Songs, artists or a YouTube link"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("Fixture\n")
        let song = app.buttons["row-fixture-2"]
        XCTAssertTrue(song.waitForExistence(timeout: 10))
        capture("SearchResults", app: app)
        // Chips narrow the same results without searching again.
        app.buttons["Albums"].tap()
        if managementFixtures {
            XCTAssertTrue(app.buttons["row-fixture-album-1"].waitForExistence(timeout: 10), "The Albums filter exposes the mixed collection results")
            capture("SearchAlbums", app: app)
            app.buttons["row-fixture-album-1"].tap()
            XCTAssertTrue(app.navigationBars["Fixture album 1"].waitForExistence(timeout: 10))
            tapBack(to: "Search", app: app)
            XCTAssertTrue(app.buttons["row-fixture-album-1"].exists, "Back preserves the active search chip")
            XCTAssertEqual(field.value as? String, "Fixture")
        }
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: song)
        waitForExpectations(timeout: 10)
        app.buttons["Albums"].tap()
        XCTAssertTrue(song.waitForExistence(timeout: 10))
        song.tap()
        openQueueSheet(app: app)
        XCTAssertFalse(app.buttons["queue-row-fixture-3"].exists, "Search must not queue the other results")
        XCTAssertFalse(app.buttons["queue-row-fixture-album-1"].exists, "Album rows must never be queued as songs")
        XCTAssertFalse(app.buttons["queue-row-fixture-artist"].exists, "Artist rows must never be queued as songs")
    }
    func testManagementScreens() {
        let app = launchFixtures()
        openSettings(app: app)
        XCTAssertFalse(app.switches["Autoplay"].exists)
        XCTAssertFalse(app.switches["Single saves over cellular"].exists)
        XCTAssertFalse(app.sliders["settings-volume"].exists)
        XCTAssertFalse(app.buttons["Cycle repeat"].exists)
        // The connection row reports the server's state without opening anything else.
        XCTAssertTrue(app.buttons["connection-status"].waitForExistence(timeout: 10))
        app.buttons["connection-status"].tap()
        XCTAssertTrue(app.navigationBars["YouTube Music"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.textFields["server-address"].exists)
        XCTAssertFalse(app.buttons["connect-server"].exists)
        capture("SettingsConnection", app: app)
        if managementFixtures {
            let imports = app.buttons["import-youtube-playlist"]
            XCTAssertTrue(imports.waitForExistence(timeout: 10))
            XCTAssertTrue(imports.isEnabled)
            XCTAssertFalse(app.buttons["google-sign-in"].exists, "Working access never prompts for Google")
            XCTAssertFalse(app.descendants(matching: .any)["managed-browser-status"].firstMatch.exists)
        }
        let advanced = app.buttons["Advanced"]
        reveal(advanced, app: app)
        advanced.tap()
        XCTAssertTrue(app.navigationBars["Advanced"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.textFields["remote-browser-url"].exists)
        XCTAssertFalse(app.buttons["Save browser address"].exists)
        if managementFixtures {
            let browser = app.descendants(matching: .any)["managed-browser-status"].firstMatch
            let loaded = NSPredicate(format: "value == %@", "Fixture browser")
            expectation(for: loaded, evaluatedWith: browser)
            waitForExpectations(timeout: 10)
        }
        capture("SettingsYouTube", app: app)
        let paste = app.buttons["Paste cookies.txt contents"]
        reveal(paste, app: app)
        paste.tap()
        let cookies = app.textViews["cookie-input"]
        XCTAssertTrue(cookies.waitForExistence(timeout: 10))
        let connectCookies = app.buttons["Connect YouTube Music"]
        reveal(connectCookies, app: app)
        XCTAssertFalse(connectCookies.isEnabled, "Empty cookie input cannot be sent")
        XCTAssertTrue(app.buttons["cookie-file"].exists, "cookies.txt can also be chosen from Files")
        reveal(cookies, app: app)
        cookies.tap()
        cookies.typeText("# Netscape HTTP Cookie File\nfixture.invalid TRUE / TRUE 0 FAKE fake-value")
        let done = app.toolbars.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 10), "The multiline editor must offer a keyboard Done button")
        done.tap()
        reveal(connectCookies, app: app)
        XCTAssertTrue(connectCookies.isEnabled)
        connectCookies.tap()
        let cleared = NSPredicate { _, _ in !cookies.exists || (cookies.value as? String ?? "").isEmpty }
        expectation(for: cleared, evaluatedWith: cookies)
        waitForExpectations(timeout: 10)
        tapBack(to: "YouTube Music", app: app)
        tapBack(to: "Settings", app: app)
        let downloads = app.buttons["Offline library"]
        reveal(downloads, app: app)
        downloads.tap()
        XCTAssertTrue(app.navigationBars["Downloads"].waitForExistence(timeout: 10))
        let pauseDownloads = app.buttons["downloads-pause"]
        XCTAssertTrue(pauseDownloads.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["downloads-sync"].exists)
        pauseDownloads.tap()
        let resumeDownloads = app.buttons["downloads-resume"]
        XCTAssertTrue(resumeDownloads.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Downloads paused"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["downloads-pause"].exists)
        XCTAssertFalse(app.buttons["downloads-sync"].exists)
        resumeDownloads.tap()
        XCTAssertTrue(app.buttons["downloads-pause"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["downloads-sync"].exists)
        tapBack(to: "Settings", app: app)

        for page in ["Jobs", "Imports", "YouTube Playlists"] {
            let link = app.staticTexts[page]
            reveal(link, app: app)
            link.tap()
            XCTAssertTrue(app.navigationBars[page].waitForExistence(timeout: 10))
            if managementFixtures {
                switch page {
                case "Jobs":
                    XCTAssertTrue(app.staticTexts["Fixture failed job"].waitForExistence(timeout: 10))
                    XCTAssertTrue(app.buttons["Retry"].exists)
                    app.buttons["job-filter-attention"].tap()
                    expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: app.staticTexts["Fixture running job"])
                    waitForExpectations(timeout: 10)
                    XCTAssertTrue(app.staticTexts["Fixture failed job"].exists, "Needs attention keeps failed jobs")
                    app.buttons["Dismiss"].firstMatch.tap()
                    XCTAssertTrue(app.buttons["Dismiss job"].waitForExistence(timeout: 10), "Dismissing a job asks for confirmation")
                    app.buttons["Dismiss job"].tap()
                case "Imports":
                    XCTAssertTrue(app.staticTexts["Fixture import"].waitForExistence(timeout: 10))
                    XCTAssertTrue(app.buttons["Open label"].exists, "Imports open their linked label")
                    XCTAssertTrue(app.buttons["Show failed jobs"].exists, "Imports with failures link to Jobs")
                    app.buttons["Track details"].firstMatch.tap()
                    XCTAssertTrue(app.staticTexts["Fixture import track"].waitForExistence(timeout: 10))
                    capture("ImportDetails", app: app)
                    app.buttons["Done"].tap()
                default:
                    XCTAssertTrue(app.staticTexts["Fixture YouTube playlist"].waitForExistence(timeout: 10))
                    XCTAssertTrue(app.buttons["Import playlist"].isEnabled)
                    XCTAssertFalse(app.buttons["connection-warning"].exists)
                }
            }
            capture(page.replacingOccurrences(of: " ", with: ""), app: app)
            tapBack(to: "Settings", app: app)
        }
    }
    func testQueueSheetPreservesUnderlyingTab() {
        let app = launchFixtures()
        selectHome(app)
        let shortcut = app.buttons["shortcut-fixture-album-1"]
        XCTAssertTrue(shortcut.waitForExistence(timeout: 10))
        shortcut.tap()
        XCTAssertTrue(app.navigationBars["Fixture album 1"].waitForExistence(timeout: 10))
        let first = app.buttons["row-fixture-1"]
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        first.tap()
        openQueueSheet(app: app)
        XCTAssertTrue(app.otherElements["queue-now-playing"].exists || app.staticTexts["Fixture song 1"].exists)
        let next = app.buttons["queue-row-fixture-2"]
        XCTAssertTrue(next.waitForExistence(timeout: 10), "The album's next song is queued")
        capture("QueueSheet", app: app)
        XCTAssertFalse(app.buttons["queue-actions-fixture-2"].exists)
        XCTAssertTrue(app.buttons["song-labels-fixture-2"].exists)
        next.press(forDuration: 0.8)
        XCTAssertTrue(app.buttons["Remove from queue"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Choose labels"].exists)
        app.buttons["Remove from queue"].tap()
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: next)
        waitForExpectations(timeout: 10)
        XCTAssertTrue(app.staticTexts["Nothing queued"].waitForExistence(timeout: 10))
        app.navigationBars["Play queue"].buttons["Done"].tap()
        let closePlayer = app.buttons["Close player"]
        XCTAssertTrue(closePlayer.waitForExistence(timeout: 10))
        closePlayer.tap()
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: closePlayer)
        waitForExpectations(timeout: 10)
        XCTAssertTrue(app.navigationBars["Fixture album 1"].exists, "Queue edits must not replace the tab's collection")
        XCTAssertTrue(app.buttons["row-fixture-2"].exists, "The album still lists the song removed from the queue")
        tapBackToHome(app)
    }
    func testQueueAlbumLinkStaysOnTheActiveTab() {
        let app = launchFixtures()
        selectHome(app)
        let shortcut = app.buttons["shortcut-fixture-album-1"]
        XCTAssertTrue(shortcut.waitForExistence(timeout: 10))
        shortcut.tap()
        let first = app.buttons["row-fixture-1"]
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        first.tap()

        select("Library", title: "Your Library", app: app)
        app.buttons["Albums"].tap()
        XCTAssertTrue(app.buttons["library-item-fixture-album-1"].waitForExistence(timeout: 10))
        openQueueSheet(app: app)
        let actions = app.buttons["queue-row-fixture-2"]
        XCTAssertTrue(actions.waitForExistence(timeout: 10))
        actions.press(forDuration: 0.8)
        app.buttons["Go to album"].tap()
        XCTAssertTrue(app.navigationBars["Fixture album 1"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.navigationBars["Play queue"].exists)
        XCTAssertFalse(app.buttons["Close player"].exists)
        XCTAssertTrue(app.tabBars.buttons["Library"].isSelected)
        tapBack(to: "Your Library", app: app)
        select("Library", title: "Your Library", app: app)
        select("Home", title: "Fixture album 1", app: app)
    }
    func testMainScreens() {
        let app = XCUIApplication()
        app.launchArguments = ["--fixtures"]
        app.launchEnvironment["ZAY_FIXTURE_SERVER"] = "http://127.0.0.1:18765"
        app.launch()
        selectHome(app)
        XCTAssertTrue(app.buttons["shortcut-fixture-album-1"].waitForExistence(timeout: 10), "Home shows recent shortcuts")
        capture("Home", app: app)
        let songForPlaylist = app.buttons["song-labels-fixture-4"]
        reveal(songForPlaylist, app: app)
        XCTAssertEqual(songForPlaylist.value as? String, "In library")
        XCTAssertFalse(app.buttons["song-actions-fixture-4"].exists)
        songForPlaylist.tap()
        XCTAssertTrue(app.navigationBars["Choose labels"].waitForExistence(timeout: 10))
        let selectedSong = app.staticTexts["playlist-selected-song"]
        XCTAssertTrue(selectedSong.waitForExistence(timeout: 10))
        XCTAssertEqual(selectedSong.label, "Fixture song 4", "The sheet must receive the selected recording on its first presentation")
        let playlistChoice = app.descendants(matching: .any)["playlist-choice-fixture-playlist"].firstMatch
        XCTAssertTrue(playlistChoice.waitForExistence(timeout: 10))
        capture("LabelPicker", app: app)
        reveal(playlistChoice, app: app)
        let saveLabels = app.navigationBars["Choose labels"].buttons["Done"]
        XCTAssertFalse(saveLabels.isEnabled)
        playlistChoice.tap()
        XCTAssertTrue(saveLabels.isEnabled, "Label changes are staged until Done")
        playlistChoice.tap()
        XCTAssertFalse(saveLabels.isEnabled, "Toggling back cancels the draft")
        playlistChoice.tap()
        saveLabels.tap()
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: saveLabels)
        waitForExpectations(timeout: 10)
        select("Search", title: "Search", app: app)
        XCTAssertTrue(app.searchFields["Songs, artists or a YouTube link"].waitForExistence(timeout: 10))
        capture("Search", app: app)
        select("Library", title: "Your Library", app: app)
        XCTAssertTrue(app.buttons["Liked Songs"].exists || app.staticTexts["Liked Songs"].exists)
        capture("Library", app: app)
        app.staticTexts["Liked Songs"].tap()
        XCTAssertTrue(app.navigationBars["Liked Songs"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Fixture song 1"].waitForExistence(timeout: 10))
        capture("Liked", app: app)
        tapBack(to: "Your Library", app: app)
        app.buttons["library-sort"].tap()
        app.buttons["Downloads"].tap()
        XCTAssertTrue(app.navigationBars["Downloads"].waitForExistence(timeout: 10))
        let offline = app.descendants(matching: .any)["downloads-storage"].firstMatch
        XCTAssertTrue(offline.waitForExistence(timeout: 10))
        capture("Downloads", app: app)
        XCTAssertTrue(app.buttons["downloads-sync"].exists)
        XCTAssertFalse(app.buttons["Remove download"].exists)
        tapBack(to: "Your Library", app: app)
        // Labels are the default Library filter.
        let playlistRow = app.buttons["library-item-fixture-playlist"]
        reveal(playlistRow, app: app)
        playlistRow.tap()
        XCTAssertTrue(app.navigationBars["Fixture playlist"].waitForExistence(timeout: 10))
        let playlistTrack = app.buttons["row-fixture-2"]
        let playlistActions = app.buttons["collection-actions"]
        XCTAssertTrue(playlistActions.waitForExistence(timeout: 10))
        playlistActions.tap()
        let editOrder = app.buttons["Edit order"]
        XCTAssertTrue(editOrder.waitForExistence(timeout: 10))
        editOrder.tap()
        let done = app.navigationBars.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 10))
        reveal(playlistTrack, app: app)
        let firstTrack = app.buttons["row-fixture-1"]
        let window = app.windows.firstMatch
        let trailingX = window.frame.width - 34
        let origin = window.coordinate(withNormalizedOffset: .zero)
        let handle = origin.withOffset(CGVector(dx: trailingX, dy: playlistTrack.frame.midY - window.frame.minY))
        let destination = origin.withOffset(CGVector(dx: trailingX, dy: firstTrack.frame.midY - window.frame.minY - 12))
        handle.press(forDuration: 0.2, thenDragTo: destination)
        expectation(for: NSPredicate(format: "value == %@", "Label position 1"), evaluatedWith: playlistTrack)
        waitForExpectations(timeout: 10)
        done.tap()
        reveal(playlistTrack, app: app)
        playlistTrack.swipeLeft()
        app.buttons["Remove from this label"].tap()
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: playlistTrack)
        waitForExpectations(timeout: 10)
        capture("LabelTracks", app: app)
        let undo = app.buttons["Undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5))
        undo.tap()
        reveal(playlistTrack, app: app)
        XCTAssertEqual(playlistTrack.value as? String, "Label position 1")
        selectHome(app)
        XCTAssertFalse(app.navigationBars["Fixture playlist"].exists, "A collection header must not leak into Home")
        reveal(app.buttons["row-fixture-1"], app: app)
        capture("HomeRestored", app: app)
        select("Library", title: "Fixture playlist", app: app)
        XCTAssertTrue(app.buttons["row-fixture-4"].waitForExistence(timeout: 10), "Returning to Library must preserve its edited playlist")
        capture("LabelRestored", app: app)
        playlistActions.tap()
        XCTAssertTrue(app.buttons["Edit order"].waitForExistence(timeout: 10))
        capture("CollectionActions", app: app)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)).tap()
        // The toolbar "+" creates a label and opens it; the row's menu renames and deletes it.
        tapBack(to: "Your Library", app: app)
        app.buttons["library-new-playlist"].tap()
        let nameField = app.alerts.textFields["Label name"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 10))
        nameField.typeText("Native mix")
        app.alerts.buttons["Create"].tap()
        XCTAssertTrue(app.navigationBars["Native mix"].waitForExistence(timeout: 10))
        tapBack(to: "Your Library", app: app)
        let created = app.staticTexts["Native mix"]
        XCTAssertTrue(created.waitForExistence(timeout: 10))
        created.press(forDuration: 1.5)
        app.buttons["Rename label"].tap()
        let renameField = app.alerts.textFields["Label name"]
        XCTAssertTrue(renameField.waitForExistence(timeout: 10))
        renameField.tap()
        renameField.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "Native mix".count) + "Renamed mix")
        app.alerts.buttons["Save"].tap()
        let renamed = app.staticTexts["Renamed mix"]
        XCTAssertTrue(renamed.waitForExistence(timeout: 10))
        capture("Labels", app: app)
        renamed.press(forDuration: 1.5)
        app.buttons["Delete label"].tap()
        app.buttons["Delete label"].tap()
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: renamed)
        waitForExpectations(timeout: 10)
        openSettings(app: app)
        XCTAssertFalse(app.switches["Autoplay"].exists)
        capture("Settings", app: app)
        tapBackToHome(app)
        let firstSong = app.buttons["row-fixture-1"]
        reveal(firstSong, app: app)
        firstSong.tap()
        let miniPlayer = app.buttons["mini-player"]
        XCTAssertTrue(miniPlayer.waitForExistence(timeout: 10))
        XCTAssertTrue(miniPlayer.isHittable, "The mini player must open the player sheet")
        XCTAssertTrue(app.buttons["Previous track"].isHittable)
        XCTAssertTrue(app.buttons["Next track"].isHittable)
        XCTAssertFalse(app.buttons["current-like"].exists)
        miniPlayer.tap()
        let closePlayer = app.buttons["Close player"]
        XCTAssertTrue(closePlayer.waitForExistence(timeout: 10))
        let albumLink = app.buttons["now-playing-album"]
        XCTAssertTrue(albumLink.waitForExistence(timeout: 10))
        XCTAssertEqual(albumLink.label, "Fixture song 1")
        XCTAssertTrue(app.buttons["current-like"].exists, "Library songs can be liked from the player")
        XCTAssertTrue(app.buttons["now-playing-actions"].exists)
        XCTAssertFalse(app.sliders["Volume"].exists)
        capture("NowPlaying", app: app)
        closePlayer.tap()
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: closePlayer)
        waitForExpectations(timeout: 10)
    }
}
