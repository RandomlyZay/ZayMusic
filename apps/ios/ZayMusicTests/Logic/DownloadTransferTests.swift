import XCTest
@testable import ZayMusic

final class DownloadTransferTests: XCTestCase {
    private let rawOpus = URL(string: "https://example.invalid/rest/download?id=song")!
    private let legacyMP4 = URL(string: "https://example.invalid/api/fetch/audio/song/original.mp4?alac=true")!
    private let legacyAAC = URL(string: "https://example.invalid/api/fetch/audio/song")!
    private let legacyRaw = URL(string: "https://example.invalid/rest/download?id=song")!

    private func currentTag(id: String = "song", ticket: UInt64 = 2, opus: Bool = true) -> DownloadTransferTag {
        DownloadTransferTag(id: id, ticket: ticket, version: DownloadTransferTag.currentVersion, originalOpus: opus)
    }

    private func legacyTag(id: String = "song", ticket: UInt64 = 1) -> DownloadTransferTag {
        DownloadTransferTag(id: id, ticket: ticket, version: 1, originalOpus: false)
    }

    private func response(_ status: Int?, _ mime: String?, _ expected: Int64?) -> DownloadTransferHTTPResponse {
        DownloadTransferHTTPResponse(statusCode: status, contentType: mime, expectedBytes: expected)
    }

    func testRejectsMismatchedTrackOriginOrUnsupportedTaskFormat() {
        XCTAssertTrue(DownloadTransferPolicy.belongsToServer(rawOpus, server: "https://EXAMPLE.invalid:443"))
        XCTAssertFalse(DownloadTransferPolicy.belongsToServer(rawOpus, server: "https://old.invalid"))
        XCTAssertFalse(DownloadTransferPolicy.belongsToServer(rawOpus, server: "http://example.invalid"))
        XCTAssertEqual(DownloadTransferPolicy.restoreDecision(url: rawOpus, tag: currentTag(id: "other"), songSuffix: nil), .cancel)
        XCTAssertNil(DownloadTransferTag.decode(#"{"id":"song","ticket":1,"v":2,"format":"unknown"}"#))
        XCTAssertNil(DownloadTransferTag.decode(#"{"id":"song","ticket":1,"v":3,"format":"opus"}"#))
    }

    func testNewTagIsVersionedAndLegacyDescriptionsDecode() throws {
        let encoded = DownloadTransferTag.encode(id: "song", ticket: 42, originalOpus: true)
        let decoded = try XCTUnwrap(DownloadTransferTag.decode(encoded))
        XCTAssertEqual(decoded, DownloadTransferTag(id: "song", ticket: 42, version: 2, originalOpus: true))
        XCTAssertTrue(decoded.isCurrent)

        let plain = try XCTUnwrap(DownloadTransferTag.decode(#"{"id":"song","ticket":7}"#))
        XCTAssertEqual(plain, DownloadTransferTag(id: "song", ticket: 7, version: 1, originalOpus: false))
        XCTAssertFalse(plain.isCurrent)

        let audio = try XCTUnwrap(DownloadTransferTag.decode(DownloadTransferTag.encode(id: "a", ticket: 1, originalOpus: false)))
        XCTAssertFalse(audio.originalOpus)
        XCTAssertNil(DownloadTransferTag.decode("not json"))
        XCTAssertNil(DownloadTransferTag.decode(#"{"id":"song"}"#))
    }

    func testOpusSongDetectionNormalizesSuffix() {
        XCTAssertTrue(DownloadTransferPolicy.isOpusSong(["suffix": "opus"]))
        XCTAssertTrue(DownloadTransferPolicy.isOpusSong(["suffix": ".OPUS"]))
        XCTAssertFalse(DownloadTransferPolicy.isOpusSong(["suffix": "mp3"]))
        XCTAssertFalse(DownloadTransferPolicy.isOpusSong([:]))
    }

    func testRestoreCancelsStaleAACAndOpusMP4ButKeepsValidDownloads() {
        // Old AAC transfers always contain converted bytes.
        XCTAssertEqual(DownloadTransferPolicy.restoreDecision(url: legacyAAC, tag: legacyTag(), songSuffix: "mp3"), .cancel)
        XCTAssertEqual(DownloadTransferPolicy.restoreDecision(url: legacyAAC, tag: legacyTag(), songSuffix: "opus"), .cancel)

        // Old MP4 is stale for Opus but remains valid for routes that still use it.
        XCTAssertEqual(DownloadTransferPolicy.restoreDecision(url: legacyMP4, tag: legacyTag(), songSuffix: "opus"), .cancel)
        XCTAssertEqual(DownloadTransferPolicy.restoreDecision(url: legacyMP4, tag: legacyTag(), songSuffix: nil), .cancel)
        XCTAssertEqual(DownloadTransferPolicy.restoreDecision(url: legacyMP4, tag: legacyTag(), songSuffix: "ogg"),
                       .keep(originalOpus: false))
        XCTAssertEqual(DownloadTransferPolicy.restoreDecision(url: legacyMP4, tag: legacyTag(), songSuffix: "webm"),
                       .keep(originalOpus: false))

        // Old direct downloads remain valid and still use strict checks for Opus.
        XCTAssertEqual(DownloadTransferPolicy.restoreDecision(url: legacyRaw, tag: legacyTag(), songSuffix: "mp3"),
                       .keep(originalOpus: false))
        XCTAssertEqual(DownloadTransferPolicy.restoreDecision(url: legacyRaw, tag: legacyTag(), songSuffix: "opus"),
                       .keep(originalOpus: true))

        // New tagged tasks survive restart, but an Opus task must point at the raw route.
        XCTAssertEqual(DownloadTransferPolicy.restoreDecision(url: rawOpus, tag: currentTag(), songSuffix: nil),
                       .keep(originalOpus: true))
        XCTAssertEqual(DownloadTransferPolicy.restoreDecision(url: legacyMP4, tag: currentTag(), songSuffix: nil), .cancel)
        XCTAssertEqual(DownloadTransferPolicy.restoreDecision(url: legacyMP4, tag: currentTag(opus: false), songSuffix: nil),
                       .keep(originalOpus: false))
        XCTAssertEqual(DownloadTransferPolicy.restoreDecision(url: legacyAAC, tag: currentTag(opus: false), songSuffix: nil), .cancel)
        XCTAssertEqual(DownloadTransferPolicy.restoreDecision(url: nil, tag: currentTag(), songSuffix: nil), .cancel)
    }

    func testCompletionRacingRestorationRejectsStaleAACAndMP4BeforeRestoreRuns() {
        let ok = response(200, "audio/mp4", 100)
        XCTAssertEqual(DownloadTransferPolicy.completionDecision(
            url: legacyAAC, tag: legacyTag(), songSuffix: "opus", response: ok, actualBytes: 100),
                       .fail(reason: "interrupted"))
        XCTAssertEqual(DownloadTransferPolicy.completionDecision(
            url: legacyMP4, tag: legacyTag(), songSuffix: "opus", response: ok, actualBytes: 100),
                       .fail(reason: "interrupted"))
        XCTAssertEqual(DownloadTransferPolicy.completionDecision(
            url: legacyMP4, tag: currentTag(), songSuffix: nil, response: response(200, "audio/ogg", 100), actualBytes: 100),
                       .fail(reason: "interrupted"))

        // A valid old non-Opus MP4 task can still complete while restoration is in flight.
        XCTAssertEqual(DownloadTransferPolicy.completionDecision(
            url: legacyMP4, tag: legacyTag(), songSuffix: "ogg", response: ok, actualBytes: 100), .complete)
        XCTAssertEqual(DownloadTransferPolicy.completionDecision(
            url: rawOpus, tag: currentTag(), songSuffix: nil, response: response(200, "audio/opUS; codecs=opus", 100),
            actualBytes: 100), .complete)
    }

    func testRangeResumeRequiresTheWholeAssembledOpusFile() {
        func check(_ range: String?, actual: Int64 = 100, expected: Int64? = 25) -> DownloadTransferCompletionDecision {
            let response = DownloadTransferHTTPResponse(statusCode: 206, contentType: "audio/ogg",
                                                        expectedBytes: expected, contentRange: range)
            return DownloadTransferPolicy.completionDecision(
                url: rawOpus, tag: currentTag(), songSuffix: nil, response: response, actualBytes: actual)
        }
        XCTAssertEqual(check("bytes 75-99/100"), .complete)
        XCTAssertEqual(check("Bytes 75-99/100", expected: 100), .complete)
        XCTAssertEqual(check("bytes 0-99/100", expected: nil), .complete)
        XCTAssertEqual(check("bytes 75-99/100", actual: 25), .fail(reason: "http"))
        XCTAssertEqual(check("bytes 75-99/100", actual: 99), .fail(reason: "http"))
        for bad in [nil, "bytes */100", "bytes 0-24/100", "bytes 75-100/100", "bytes 101-99/100",
                    "bytes 75-99/*", "bytes 75-99/101", "other 75-99/100", "bytes 75-99/100/100",
                    "bytes -1-99/100", "bytes 100-99/100", "bytes 75-99/9999999999999999999999"] {
            XCTAssertEqual(check(bad), .fail(reason: "http"))
        }
    }

    func testOriginalOpusRequiresCompleteSuccessfulResponse() {
        let tag = currentTag()
        for (status, mime, expected, actual) in [
            (200, "audio/ogg", 100, 100),
            (200, "audio/opus", nil, 100),
            (200, "application/octet-stream", 100, 100),
            (200, "audio/ogg; codecs=opus", -1, 100),
        ] as [(Int, String, Int64?, Int64)] {
            XCTAssertEqual(DownloadTransferPolicy.completionDecision(
                url: rawOpus, tag: tag, songSuffix: nil,
                response: response(status, mime, expected), actualBytes: actual), .complete,
                "\(status) \(mime) expected=\(String(describing: expected)) actual=\(actual)")
        }

        for (status, mime, expected, actual) in [
            (206, "audio/ogg", 100, 100),
            (204, "audio/ogg", 0, 0),
            (404, "audio/ogg", 100, 100),
            (500, "application/json", 100, 100),
            (302, "audio/ogg", 100, 100),
            (200, "text/html", 100, 100),
            (200, "application/json", 100, 100),
            (200, "audio/mp4", 100, 100),
            (200, "video/mp4", 100, 100),
            (200, nil, 100, 100),
            (200, "", 100, 100),
            (200, "audio/ogg", 100, 0),
            (200, "audio/ogg", nil, 0),
            (200, "audio/ogg", 100, nil),
            (200, "audio/ogg", 200, 100),
            (200, "audio/ogg", 100, 101),
            (200, "audio/ogg", 0, 100),
        ] as [(Int, String?, Int64?, Int64?)] {
            let decision = DownloadTransferPolicy.completionDecision(
                url: rawOpus, tag: tag, songSuffix: nil,
                response: response(status, mime, expected), actualBytes: actual)
            XCTAssertEqual(decision, .fail(reason: "http"),
                           "\(status) \(String(describing: mime)) expected=\(String(describing: expected)) actual=\(String(describing: actual))")
        }
    }

    func testLegacyOpusRawTaskStillGetsStrictValidation() {
        let decision = DownloadTransferPolicy.completionDecision(
            url: legacyRaw, tag: legacyTag(), songSuffix: "opus",
            response: response(200, "audio/mp4", 100), actualBytes: 100)
        XCTAssertEqual(decision, .fail(reason: "http"))
        XCTAssertEqual(DownloadTransferPolicy.completionDecision(
            url: legacyRaw, tag: legacyTag(), songSuffix: "mp3",
            response: response(200, "audio/mpeg", 100), actualBytes: 100), .complete)
    }

    func testLegacyNonOpusKeepsExistingHTTPRules() {
        XCTAssertEqual(DownloadTransferPolicy.completionDecision(
            url: legacyRaw, tag: legacyTag(), songSuffix: "flac",
            response: response(200, "audio/flac", nil), actualBytes: nil), .complete)
        XCTAssertEqual(DownloadTransferPolicy.completionDecision(
            url: legacyRaw, tag: legacyTag(), songSuffix: "flac",
            response: response(200, "text/html", 10), actualBytes: 10), .fail(reason: "http"))
        XCTAssertEqual(DownloadTransferPolicy.completionDecision(
            url: legacyRaw, tag: legacyTag(), songSuffix: "flac",
            response: response(503, "audio/flac", 10), actualBytes: 10), .fail(reason: "http"))
        XCTAssertEqual(DownloadTransferPolicy.completionDecision(
            url: legacyRaw, tag: legacyTag(), songSuffix: "flac",
            response: response(nil, "audio/flac", 10), actualBytes: 10), .fail(reason: "http"))
    }

    func testNewerTaskAfterPauseResumeIsAcceptedWhileOldTaskStaysStale() throws {
        // Old MP4 Opus task is stale from launch through its racing callback.
        let oldTag = legacyTag(ticket: 10)
        XCTAssertEqual(DownloadTransferPolicy.restoreDecision(url: legacyMP4, tag: oldTag, songSuffix: "opus"), .cancel)
        XCTAssertEqual(DownloadTransferPolicy.completionDecision(
            url: legacyMP4, tag: oldTag, songSuffix: "opus",
            response: response(200, "audio/ogg", 100), actualBytes: 100), .fail(reason: "interrupted"))

        // Pausing suspends the active transfer; resuming a new task uses a new tagged
        // description and a new ticket, so it is kept and allowed to commit.
        XCTAssertEqual(DownloadPause.action(for: .running, paused: true), .suspend)
        XCTAssertEqual(DownloadPause.action(for: .suspended, paused: false), .resume)
        let newer = try XCTUnwrap(DownloadTransferTag.decode(
            DownloadTransferTag.encode(id: "song", ticket: 11, originalOpus: true)))
        XCTAssertNotEqual(newer.ticket, oldTag.ticket)
        XCTAssertEqual(DownloadTransferPolicy.restoreDecision(url: rawOpus, tag: newer, songSuffix: nil),
                       .keep(originalOpus: true))
        XCTAssertEqual(DownloadTransferPolicy.completionDecision(
            url: rawOpus, tag: newer, songSuffix: nil,
            response: response(200, "application/octet-stream", nil), actualBytes: 4096), .complete)
    }
}
