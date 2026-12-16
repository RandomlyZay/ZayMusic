import XCTest
@testable import ZayMusic

final class OpusReadRangeTests: XCTestCase {
    func testProbeSelectsBothFormatsOnlyForPotentiallyLongOpusSources() {
        for format in OpusPlaybackFormat.allCases {
            let path = URL(fileURLWithPath: "/audio/local." + format.downloadSuffix)
            XCTAssertEqual(OpusPlaybackFormat(file: path), format)
        }
        XCTAssertEqual(OpusPlaybackFormat.requiredChecks(for: [["suffix": "flac", "duration": 30_000]]), [])
        XCTAssertEqual(OpusPlaybackFormat.requiredChecks(for: [["suffix": "opus", "duration": 723]]), [.wav])
        XCTAssertEqual(OpusPlaybackFormat.requiredChecks(for: [["suffix": "opus", "duration": 12_000]]), [.wav, .caf])
        XCTAssertEqual(OpusPlaybackFormat.requiredChecks(for: [["suffix": "opus"]]), [.wav, .caf])
    }

    func testPlaybackProbeNeedsBothPlayableAndCorrectLength() {
        XCTAssertTrue(OpusPlaybackProbe.accepts(playable: true, duration: 0.25))
        XCTAssertFalse(OpusPlaybackProbe.accepts(playable: false, duration: 0.25))
        for duration in [0.0, 4, .infinity, .nan] {
            XCTAssertFalse(OpusPlaybackProbe.accepts(playable: true, duration: duration))
        }
    }

    func testResumedUnalignedReadStopsAtOriginalEnd() throws {
        let read = try XCTUnwrap(OpusReadRange(fileSize: 400, requested: 13, current: 22,
                                               length: 29, toEnd: false))
        XCTAssertEqual(read.offset, 22)
        XCTAssertEqual(read.count, 20)
        XCTAssertTrue(read.finishesRequest)
    }

    func testToEndIgnoresLengthAndChunksWorkForCancellation() throws {
        let first = try XCTUnwrap(OpusReadRange(fileSize: 100_010, requested: 10, current: 0,
                                                length: 2, toEnd: true))
        XCTAssertEqual(first.offset, 10)
        XCTAssertEqual(first.count, 65_536)
        XCTAssertFalse(first.finishesRequest)
        let last = try XCTUnwrap(OpusReadRange(fileSize: 100_010, requested: 10, current: 65_546,
                                               length: 2, toEnd: true))
        XCTAssertEqual(last.count, 34_464)
        XCTAssertTrue(last.finishesRequest)
    }

    func testShortProbeEOFAndOverflow() throws {
        let read = try XCTUnwrap(OpusReadRange(fileSize: 1024, requested: 1022, current: 1022,
                                               length: .max, toEnd: false))
        XCTAssertEqual(read.count, 2)
        XCTAssertTrue(read.finishesRequest)
        for offset: Int64 in [1024, .max] {
            let end = try XCTUnwrap(OpusReadRange(fileSize: 1024, requested: offset, current: offset,
                                                  length: .max, toEnd: false))
            XCTAssertEqual(end.count, 0)
            XCTAssertTrue(end.finishesRequest)
        }
        XCTAssertNil(OpusReadRange(fileSize: 1, requested: -1, current: 0, length: 1, toEnd: false))
        XCTAssertNil(OpusReadRange(fileSize: 1, requested: 0, current: -1, length: 1, toEnd: true))
        XCTAssertNil(OpusReadRange(fileSize: 1, requested: 0, current: 0, length: -1, toEnd: false))
    }
}
