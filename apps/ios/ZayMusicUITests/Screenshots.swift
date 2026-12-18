import UIKit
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
    /// it proves states the base fixtures cannot, such as a song with no saved album.
    /// Set TEST_RUNNER_ZAY_MANAGEMENT_FIXTURES=1 when the server runs with that flag.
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
        // Rows being re-created by a refresh briefly have no frame; asking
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
    /// The label sheet saves every tap at once, so it carries no Done or Cancel and a
    /// swipe is the way out.
    func openLabelPicker(_ row: XCUIElement, app: XCUIApplication) {
        reveal(row, app: app)
        row.tap()
        XCTAssertTrue(app.navigationBars["Choose labels"].waitForExistence(timeout: 10))
    }
    func labelChoice(_ id: String, app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["playlist-choice-\(id)"].firstMatch
    }
    /// The choice's value is "<count> songs, <membership>"; the check is the membership half.
    func expectLabel(_ choice: XCUIElement, checked: Bool, app: XCUIApplication) {
        let format = checked ? "value CONTAINS %@" : "NOT (value CONTAINS %@)"
        expectation(for: NSPredicate(format: format, "With this label"), evaluatedWith: choice)
        waitForExpectations(timeout: 20)
    }

    /// A disabled button can still report the correct membership while dimming
    /// its green check. Sample only the trailing quarter, well clear of artwork.
    private func assertGreenCheck(_ choice: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        guard let image = choice.screenshot().image.cgImage,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: 48, height: 48, bitsPerComponent: 8, bytesPerRow: 192,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else {
            return XCTFail("Could not read the label row", file: file, line: line)
        }
        context.draw(image, in: CGRect(x: -144, y: 0, width: 192, height: 48))
        let green = withExtendedLifetime(context) {
            stride(from: 0, to: 48 * 48 * 4, by: 4).filter {
                bytes[$0] < 95 && bytes[$0 + 1] > 175 && bytes[$0 + 2] < 145
            }
        }
        XCTAssertGreaterThan(green.count, 10, "The selected label should keep its green check", file: file, line: line)
    }

    /// A medium sheet dismisses from its body, a large one from its top bar; either must go.
    func dismissPicker(_ bar: XCUIElement, app: XCUIApplication) {
        let window = app.windows.firstMatch
        for dy in [0.55, 0.12] where bar.exists {
            let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: dy))
            start.press(forDuration: 0.1, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98)))
        }
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: bar)
        waitForExpectations(timeout: 10)
    }
    func testStartRadioFromSongMenuPreservesProviderOrder() {
        let app = launchFixtures()
        selectHome(app)
        let album = app.buttons["shortcut-fixture-album-1"]
        XCTAssertTrue(album.waitForExistence(timeout: 10))
        album.tap()
        let song = app.buttons["row-fixture-1"]
        XCTAssertTrue(song.waitForExistence(timeout: 10))
        song.press(forDuration: 0.8)
        let radio = app.buttons["song-start-radio"]
        XCTAssertTrue(radio.waitForExistence(timeout: 5))
        capture("StartSongRadio", app: app)
        radio.tap()
        openQueueSheet(app: app)
        let first = app.buttons["queue-row-yt:fixtureRad3"]
        let second = app.buttons["queue-row-yt:fixtureRad1"]
        let third = app.buttons["queue-row-yt:fixtureRad2"]
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertTrue(second.exists && third.exists)
        XCTAssertLessThan(first.frame.minY, second.frame.minY)
        XCTAssertLessThan(second.frame.minY, third.frame.minY)
        XCTAssertFalse(app.switches["queue-autoplay"].exists)
        XCTAssertFalse(app.buttons["queue-row-fixture-2"].exists)
        capture("SongRadioQueue", app: app)
        app.navigationBars["Play queue"].buttons["Done"].tap()
        let actions = app.buttons["now-playing-actions"]
        XCTAssertTrue(actions.waitForExistence(timeout: 10))
        actions.tap()
        XCTAssertTrue(radio.waitForExistence(timeout: 5))
    }

    func testSearchShowsDistinctTrackDetailsForBothSources() {
        let app = launchFixtures()
        select("Search", title: "Search", app: app)
        let field = app.searchFields["Songs, artists or a YouTube link"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("huis clos memodemo\n")
        let video = app.buttons["row-yt:fixtureHCv1"]
        let song = app.buttons["row-yt:fixtureHCs2"]
        XCTAssertTrue(video.waitForExistence(timeout: 10))
        XCTAssertTrue(song.waitForExistence(timeout: 10))
        XCTAssertLessThan(video.frame.midY, song.frame.midY)
        XCTAssertTrue(app.staticTexts["More results"].exists)
        XCTAssertTrue(video.label.contains("YouTube video"), video.label)
        XCTAssertTrue(video.label.contains("3:20"), video.label)
        XCTAssertTrue(song.label.contains("YouTube Music song"), song.label)
        XCTAssertTrue(song.label.contains("METRO JAMMERS"), song.label)
        XCTAssertTrue(song.label.contains("3:20"), song.label)
        XCTAssertTrue(app.buttons["song-labels-yt:fixtureHCv1"].label.contains("YouTube video"))
        XCTAssertTrue(app.buttons["song-labels-yt:fixtureHCs2"].label.contains("YouTube Music song"))
        capture("SearchTrackDetails", app: app)
        openLabelPicker(app.buttons["song-labels-yt:fixtureHCs2"], app: app)
        XCTAssertTrue(app.staticTexts["YouTube Music song · 3:20"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["MEMODEMO · METRO JAMMERS"].exists)
    }

    func testArtistRadioOffersAStationAndALibraryShuffle() {
        let app = launchFixtures()
        select("Search", title: "Search", app: app)
        let field = app.searchFields["Songs, artists or a YouTube link"]
        field.tap()
        field.typeText("ZayMusic\n")
        let artist = app.buttons["row-ytartist:UCfixture"]
        XCTAssertTrue(artist.waitForExistence(timeout: 10))
        artist.tap()
        let menu = app.buttons["artist-radio"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        XCTAssertTrue(menu.isHittable)
        menu.tap()
        let station = app.buttons["artist-radio-start"]
        let saved = app.buttons["artist-library-shuffle"]
        XCTAssertTrue(station.waitForExistence(timeout: 5))
        XCTAssertTrue(station.isEnabled)
        XCTAssertTrue(saved.isEnabled)
        capture("ArtistRadioMenu", app: app)
    }

    func testArtistReleaseShelvesAndDiscographyNavigation() {
        let app = launchFixtures()
        select("Search", title: "Search", app: app)
        let field = app.searchFields["Songs, artists or a YouTube link"]
        field.tap()
        field.typeText("ZayMusic\n")
        let artist = app.buttons["row-ytartist:UCfixture"]
        XCTAssertTrue(artist.waitForExistence(timeout: 10))
        artist.tap()
        XCTAssertTrue(app.buttons["collection-play"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["artist-meta"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["See more popular songs"].waitForExistence(timeout: 10))
        capture("RemoteArtist", app: app)
        let album = app.buttons["card-MPREfixture"]
        reveal(album, app: app)
        album.tap()
        XCTAssertTrue(app.navigationBars["Fixture discovery album"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["row-yt:fixtureAlb3"].waitForExistence(timeout: 10))
        tapBack(to: "ZayMusic", app: app)
        for (kind, name, last, title) in [
            ("albums", "Albums", "MPREalbum12", "Fixture album 12"),
            ("singles", "Singles & EPs", "MPREsingle15", "Fixture single 15")
        ] {
            let all = app.buttons["artist-see-all-\(kind)"]
            reveal(all, app: app)
            all.tap()
            XCTAssertTrue(app.navigationBars[name].waitForExistence(timeout: 10))
            let release = app.buttons["row-\(last)"]
            reveal(release, app: app)
            capture("Discography-\(kind)", app: app)
            release.tap()
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10))
            XCTAssertTrue(app.buttons["row-yt:fixtureAlb1"].waitForExistence(timeout: 10))
            tapBack(to: name, app: app)
            tapBack(to: "ZayMusic", app: app)
        }
    }

    func testRankedArtistAndPendingLabelSave() {
        let app = launchFixtures()
        select("Search", title: "Search", app: app)
        let field = app.searchFields["Songs, artists or a YouTube link"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("ZayMusic\n")
        let artist = app.buttons["row-ytartist:UCfixture"]
        let album = app.buttons["row-MPREfixture"]
        let song = app.buttons["row-yt:fixtureNew1"]
        for row in [artist, album, song] {
            XCTAssertTrue(row.waitForExistence(timeout: 10))
        }
        XCTAssertLessThan(artist.frame.midY, album.frame.midY)
        XCTAssertLessThan(album.frame.midY, song.frame.midY)
        capture("SearchArtistFirst", app: app)
        artist.tap()
        XCTAssertTrue(app.buttons["artist-follow"].waitForExistence(timeout: 10))
        XCTAssertTrue(song.waitForExistence(timeout: 10))
        let labels = app.buttons["song-labels-yt:fixtureNew1"]
        openLabelPicker(labels, app: app)
        let choice = labelChoice("fixture-playlist", app: app)
        XCTAssertTrue(choice.waitForExistence(timeout: 10))
        expectation(for: NSPredicate(format: "enabled == true OR value CONTAINS %@", "With this label"),
                    evaluatedWith: choice)
        waitForExpectations(timeout: 10)
        if (choice.value as? String)?.contains("With this label") != true { choice.tap() }
        expectLabel(choice, checked: true, app: app)
        assertGreenCheck(choice)
        dismissPicker(app.navigationBars["Choose labels"], app: app)

        // The fixture leaves this request queued. A second tap must undo it
        // immediately, without waiting for an ID or showing a last-label alert.
        openLabelPicker(labels, app: app)
        let pending = labelChoice("fixture-playlist", app: app)
        XCTAssertTrue(pending.waitForExistence(timeout: 10))
        expectation(for: NSPredicate(format: "enabled == true AND value MATCHES %@",
                                      "[0-9]+ songs?, With this label"), evaluatedWith: pending)
        waitForExpectations(timeout: 10)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", "download")).firstMatch.exists)
        assertGreenCheck(pending)
        capture("LabelPickerQueued", app: app)
        pending.tap()
        expectLabel(pending, checked: false, app: app)
        XCTAssertFalse(app.buttons["Remove label"].exists)
        dismissPicker(app.navigationBars["Choose labels"], app: app)
        openLabelPicker(labels, app: app)
        let undone = labelChoice("fixture-playlist", app: app)
        XCTAssertTrue(undone.waitForExistence(timeout: 10))
        expectLabel(undone, checked: false, app: app)
        undone.tap()
        expectLabel(undone, checked: true, app: app)
        assertGreenCheck(undone)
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
        let topResult = app.descendants(matching: .any)["search-top-result"].firstMatch
        XCTAssertTrue(topResult.waitForExistence(timeout: 10), "The first result is the featured row")
        XCTAssertTrue(app.buttons["row-fixture-2"].exists, "The featured row keeps its song row identifier")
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
    private func assertDownloadSummary(_ app: XCUIApplication) {
        XCTAssertTrue(app.descendants(matching: .any)["downloads-storage"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["downloads-pause"].exists)
        XCTAssertFalse(app.buttons["downloads-sync"].exists)
        XCTAssertFalse(app.buttons["downloads-sort"].exists)
        XCTAssertFalse(app.searchFields.firstMatch.exists)
        XCTAssertFalse(app.buttons["collection-play"].exists)
        XCTAssertFalse(app.buttons["Shuffle play"].exists)
        XCTAssertFalse(app.buttons["Retry"].exists)
        XCTAssertFalse(app.staticTexts["Downloaded"].exists)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "row-")).firstMatch.exists)
        XCTAssertFalse(app.buttons["Remove download"].exists)
    }

    func testReportProblemSheetSends() {
        let app = launchFixtures()
        openSettings(app: app)
        let row = app.buttons["report-problem"]
        reveal(row, app: app)
        row.tap()
        XCTAssertTrue(app.navigationBars["Report a problem"].waitForExistence(timeout: 10))
        let field = app.descendants(matching: .any)["report-note"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("Playback stopped after switching to headphones.")
        capture("ReportProblemSheet", app: app)
        let send = app.buttons["report-send"]
        XCTAssertTrue(send.waitForExistence(timeout: 10))
        send.tap()
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: app.navigationBars["Report a problem"])
        waitForExpectations(timeout: 15)
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
    }

    func testManagementScreens() {
        let app = launchFixtures()
        openSettings(app: app)
        XCTAssertFalse(app.switches["Autoplay"].exists)
        XCTAssertFalse(app.switches["Single saves over cellular"].exists)
        XCTAssertFalse(app.sliders["settings-volume"].exists)
        XCTAssertFalse(app.buttons["Cycle repeat"].exists)
        // Settings is the user's own preferences: no server job or trash admin, and About
        // names the build without a version line.
        XCTAssertFalse(app.staticTexts["Jobs"].exists)
        XCTAssertFalse(app.staticTexts["Imports"].exists)
        XCTAssertFalse(app.staticTexts["YouTube Playlists"].exists)
        XCTAssertFalse(app.staticTexts["Recently Deleted"].exists)
        XCTAssertFalse(app.staticTexts["Version"].exists)
        XCTAssertTrue(app.staticTexts["Build"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["build-commit"].firstMatch.exists)
        XCTAssertFalse(app.buttons["connection-status"].exists)
        XCTAssertFalse(app.buttons["YouTube Music"].exists)
        XCTAssertFalse(app.staticTexts["YouTube Music"].exists)
        XCTAssertFalse(app.buttons["google-sign-in"].exists)
        let downloads = app.buttons["Offline library"]
        reveal(downloads, app: app)
        downloads.tap()
        XCTAssertTrue(app.navigationBars["Downloads"].waitForExistence(timeout: 10))
        assertDownloadSummary(app)
        app.buttons["downloads-pause"].tap()
        let resumeDownloads = app.buttons["downloads-resume"]
        XCTAssertTrue(resumeDownloads.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Downloads paused"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["downloads-pause"].exists)
        resumeDownloads.tap()
        XCTAssertTrue(app.buttons["downloads-pause"].waitForExistence(timeout: 10))
        tapBack(to: "Settings", app: app)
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
        openLabelPicker(songForPlaylist, app: app)
        let pickerBar = app.navigationBars["Choose labels"]
        let selectedSong = app.staticTexts["playlist-selected-song"]
        XCTAssertTrue(selectedSong.waitForExistence(timeout: 10))
        XCTAssertEqual(selectedSong.label, "Fixture song 4", "The sheet must receive the selected recording on its first presentation")
        XCTAssertFalse(pickerBar.buttons["Done"].exists, "Each tap saves the label, so the sheet has no Done")
        XCTAssertFalse(pickerBar.buttons["Cancel"].exists, "The sheet has no Cancel; a swipe puts it away")
        let playlistChoice = labelChoice("fixture-playlist", app: app)
        XCTAssertTrue(playlistChoice.waitForExistence(timeout: 10))
        reveal(playlistChoice, app: app)
        XCTAssertTrue((playlistChoice.value as? String ?? "").hasSuffix("Not with this label"),
                      "Fixture song 4 starts outside the fixture label")
        capture("LabelPicker", app: app)
        playlistChoice.tap()
        expectLabel(playlistChoice, checked: true, app: app)
        assertGreenCheck(playlistChoice)
        dismissPicker(pickerBar, app: app)
        // Reopening shows the tap was saved without a second confirmation step.
        openLabelPicker(songForPlaylist, app: app)
        let savedChoice = labelChoice("fixture-playlist", app: app)
        XCTAssertTrue(savedChoice.waitForExistence(timeout: 10))
        expectLabel(savedChoice, checked: true, app: app)
        capture("LabelPickerSaved", app: app)
        dismissPicker(app.navigationBars["Choose labels"], app: app)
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
        assertDownloadSummary(app)
        capture("Downloads", app: app)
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
        XCTAssertFalse(app.buttons["Retry"].exists, "A failed stream retries silently and skips instead of showing Retry")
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
        // Removing a song's only home asks first; every other tap in the sheet saves at once.
        // The richer fixtures prove a saved album is another home; the base fixtures only
        // offer the saved-album case.
        if managementFixtures {
            select("Search", title: "Search", app: app)
            let field = app.searchFields["Songs, artists or a YouTube link"]
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            field.tap()
            field.typeText("Fixture album 3\n")
            let unsavedAlbum = app.buttons["row-fixture-album-3"]
            reveal(unsavedAlbum, app: app)
            unsavedAlbum.tap()
        } else {
            select("Library", title: "Your Library", app: app)
            app.buttons["Albums"].tap()
            let savedAlbum = app.buttons["library-item-fixture-album-3"]
            reveal(savedAlbum, app: app)
            savedAlbum.tap()
        }
        XCTAssertTrue(app.navigationBars["Fixture album 3"].waitForExistence(timeout: 10))
        openLabelPicker(app.buttons["song-labels-fixture-5"], app: app)
        let onlyLabel = labelChoice("fixture-playlist", app: app)
        XCTAssertTrue(onlyLabel.waitForExistence(timeout: 10))
        reveal(onlyLabel, app: app)
        XCTAssertTrue((onlyLabel.value as? String ?? "").hasSuffix("Not with this label"))
        onlyLabel.tap()
        expectLabel(onlyLabel, checked: true, app: app)
        onlyLabel.tap()
        if managementFixtures {
            let keepLabel = app.buttons["Keep label"]
            XCTAssertTrue(keepLabel.waitForExistence(timeout: 10),
                          "Removing a song's only home asks before it leaves the library")
            capture("LastHomeConfirm", app: app)
            keepLabel.tap()
            expectLabel(onlyLabel, checked: true, app: app)
            onlyLabel.tap()
            let removeLabel = app.buttons["Remove label"]
            XCTAssertTrue(removeLabel.waitForExistence(timeout: 10))
            removeLabel.tap()
        } else {
            XCTAssertFalse(app.buttons["Keep label"].exists, "A saved album is another home, so no prompt is needed")
        }
        expectLabel(onlyLabel, checked: false, app: app)
        dismissPicker(app.navigationBars["Choose labels"], app: app)
        tapBack(to: managementFixtures ? "Search" : "Your Library", app: app)
    }
}
