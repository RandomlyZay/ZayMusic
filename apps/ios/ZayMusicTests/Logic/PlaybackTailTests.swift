import XCTest
@testable import ZayMusic

final class PlaybackTailTests: XCTestCase {
    private func scan(_ samples: [Float], channels: Int = 1, seconds: Int = 10) throws -> PlaybackTail {
        var tail = try XCTUnwrap(PlaybackTail(totalFrames: Int64(seconds * 8_000), rate: 8_000, channels: channels))
        samples.withUnsafeBufferPointer { buffer in
            for start in stride(from: 0, to: buffer.count, by: 2048) {
                let end = min(buffer.count, start + 2048)
                XCTAssertTrue(tail.append(UnsafeBufferPointer(rebasing: buffer[start..<end])))
            }
        }
        return tail
    }

    func testSecondsOfTrailingSilenceDoNotKeepTheClockRunning() throws {
        var samples = [Float](repeating: 0, count: 80_000 * 2)
        samples[112_000 - 1] = -0.5 // only the right channel, 3 seconds before EOF
        let tail = try scan(samples, channels: 2, seconds: 213)
        XCTAssertEqual(tail.startFrame, 203 * 8_000)
        let end = try XCTUnwrap(tail.endTime(itemDuration: 213))
        XCTAssertEqual(end, 210.2, accuracy: 0.001)
        XCTAssertEqual(playbackDuration(item: 213, end: end, catalog: 240), end)
    }

    func testQuietFadeAndLastNoteAfterSilenceSurvive() throws {
        var samples = [Float](repeating: 0, count: 80_000)
        samples[8_000] = 0.75
        samples[56_000 - 1] = -0.0004
        let fade = try scan(samples)
        XCTAssertEqual(try XCTUnwrap(fade.endTime(itemDuration: 10)), 7.2, accuracy: 0.001)
        samples[79_999] = 0.005
        XCTAssertNil(try scan(samples).endTime(itemDuration: 10))
    }

    func testKeepShortGapsSilentFilesAndUncertainReads() throws {
        var samples = [Float](repeating: 0, count: 80_000)
        XCTAssertNil(try scan(samples).endTime(itemDuration: 10))
        samples[75_999] = 0.2
        XCTAssertNil(try scan(samples).endTime(itemDuration: 10))
        samples[75_999] = 0
        samples[15_999] = 0.2
        let tail = try scan(samples)
        XCTAssertNil(tail.endTime(itemDuration: .nan))
        XCTAssertNil(tail.endTime(itemDuration: 120))
        XCTAssertNil(try scan(Array(samples.dropLast())).endTime(itemDuration: 10))
    }

    func testInvalidFormatsAndDamagedSamplesCannotShortenPlayback() throws {
        XCTAssertNil(PlaybackTail(totalFrames: 10, rate: .infinity, channels: 2))
        XCTAssertNil(PlaybackTail(totalFrames: 0, rate: 48_000, channels: 1))
        XCTAssertNil(PlaybackTail(totalFrames: 100, rate: 48_000, channels: 0))
        var tail = try XCTUnwrap(PlaybackTail(totalFrames: 1, rate: 48_000, channels: 2))
        for bad: [Float] in [[], [0], [0, 0, 0, 0], [.nan, 0], [0, .infinity]] {
            XCTAssertFalse(bad.withUnsafeBufferPointer { tail.append($0) })
        }
        XCTAssertNil(tail.endTime(itemDuration: 1))
    }

    func testClockUsesNativeDurationWhenAvailableAndNeverExtendsIt() {
        XCTAssertEqual(playbackDuration(item: .nan, end: .nan, catalog: 180), 180)
        XCTAssertEqual(playbackDuration(item: 172, end: .nan, catalog: 180), 172)
        XCTAssertEqual(playbackDuration(item: 172, end: 175, catalog: 180), 172)
        XCTAssertEqual(playbackDuration(item: .infinity, end: .nan, catalog: -.infinity), 0)
    }
}
