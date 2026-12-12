import Foundation
import XCTest
@testable import ZayMusic

final class PlayerLogicTests: XCTestCase {
    func testPlayerHeaderDescribesAndLinksKnownCollections() {
        for (kind, caption) in [("playlists", "LABEL"), ("albums", "ALBUM"), ("artists", "ARTIST")] {
            let context = ["kind": kind, "id": "collection", "name": "Road trip"]
            XCTAssertEqual(playerHeaderText(context: context, viaRadio: false),
                           PlayerHeaderText(caption: "PLAYING FROM \(caption)", title: "Road trip", collectionKind: kind))
        }
        XCTAssertEqual(playerHeaderText(context: ["kind": "liked"], viaRadio: false),
                       PlayerHeaderText(caption: "PLAYING FROM", title: "Liked Songs", collectionKind: "liked"))
    }

    func testPlayerHeaderPrefersAutoplayAndFallsBackSafely() {
        let playlist = ["kind": "playlists", "id": "mix", "name": "Mix"]
        XCTAssertEqual(playerHeaderText(context: playlist, viaRadio: true),
                       PlayerHeaderText(caption: "PLAYING FROM", title: "Autoplay"))
        for context in [[:], ["kind": "unknown", "name": "Mix"], ["kind": "albums", "name": " "]] {
            XCTAssertEqual(playerHeaderText(context: context, viaRadio: false), PlayerHeaderText(title: "Now playing"))
        }
        XCTAssertEqual(playerHeaderText(context: ["kind": "albums", "name": "Morning"], viaRadio: false),
                       PlayerHeaderText(caption: "PLAYING FROM ALBUM", title: "Morning"))
    }

    func testPlayerVolumeRaisesQuietTracksFourDecibels() {
        XCTAssertEqual(playerVolume(gain: pow(10, -6.0 / 20), volume: 1), Float(pow(10, -2.0 / 20)), accuracy: 0.0001)
        XCTAssertEqual(playerVolume(gain: pow(10, -18.0 / 20), volume: 1), Float(pow(10, -14.0 / 20)), accuracy: 0.0001)
    }

    func testPlayerVolumeNeverPassesUnityOrTheListenerVolume() {
        XCTAssertEqual(playerVolume(gain: 1, volume: 1), 1, "A track at its original level is never amplified")
        XCTAssertEqual(playerVolume(gain: pow(10, -1.0 / 20), volume: 1), 1, accuracy: 0.0001)
        // A loud track at half volume stays at half: the song is already at unity, so the
        // listener's setting survives the cap instead of being multiplied away.
        XCTAssertEqual(playerVolume(gain: 0.5, volume: 0.5), 0.5, accuracy: 0.0001)
        // A quiet track at half volume still gains the 4 dB within the listener's level.
        XCTAssertEqual(playerVolume(gain: 0.25, volume: 0.5), Float(0.25 * pow(10, 4.0 / 20)), accuracy: 0.0001)
        XCTAssertEqual(playerVolume(gain: 0.5, volume: 0), 0)
        XCTAssertEqual(playerVolume(gain: -1, volume: 1), 0)
        XCTAssertEqual(playerVolume(gain: .nan, volume: .nan), 1)
    }

    func testArtworkTintDarkensBrightColorsForPlayerText() {
        let green = PlayerRGB(red: 0.118, green: 0.843, blue: 0.376)
        let yellow = PlayerRGB(red: 1, green: 0.9, blue: 0)
        for color in [.white, yellow, green, .neutral] {
            XCTAssertGreaterThanOrEqual(color.darkened().contrast(with: .white), 4.5)
            let tint = color.darkened(for: green)
            XCTAssertGreaterThanOrEqual(tint.contrast(with: green), 4.5)
            XCTAssertGreaterThanOrEqual(tint.contrast(with: .white), 4.5)
        }
        let tint = yellow.darkened()
        XCTAssertEqual(tint.green / tint.red, yellow.green / yellow.red, accuracy: 0.0001)
        XCTAssertEqual(tint.blue, 0)
        XCTAssertEqual(PlayerRGB.neutral.darkened(), .neutral)
    }

    func testDominantColorTakesTheLargestOpaqueGroup() throws {
        let pixels: [UInt8] = [180, 35, 15, 255, 170, 40, 20, 255, 15, 30, 210, 255,
                               0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 127]
        let color = try XCTUnwrap(dominantPlayerColor(rgba: pixels))
        XCTAssertEqual(color.red, 175 / 255.0, accuracy: 0.0001)
        XCTAssertEqual(color.green, 37.5 / 255, accuracy: 0.0001)
        XCTAssertEqual(color.blue, 17.5 / 255, accuracy: 0.0001)
        XCTAssertNil(dominantPlayerColor(rgba: [0, 0, 0, 0]))
        XCTAssertNil(dominantPlayerColor(rgba: []))
    }
}
