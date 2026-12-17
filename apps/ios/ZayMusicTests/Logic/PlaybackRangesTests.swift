import XCTest
@testable import ZayMusic

final class PlaybackRangesTests: XCTestCase {
    func testContentRangeAcceptsOnlyExactFormats() {
        XCTAssertEqual(PlaybackRanges.fileSize(contentRange: "bytes 0-99/1000", offset: 0, count: 100), 1000)
        XCTAssertEqual(PlaybackRanges.fileSize(contentRange: "bytes 900-999/1000", offset: 900, count: 100), 1000)
        XCTAssertEqual(PlaybackRanges.fileSize(contentRange: "bytes 0-9/10", offset: 0, count: 100), 10)
        XCTAssertEqual(PlaybackRanges.fileSize(contentRange: "bytes 0-0/1", offset: 0, count: 1), 1)

        XCTAssertEqual(PlaybackRanges.fileSize(contentRange: "bytes 9223372036854775806-9223372036854775806/9223372036854775807",
                                              offset: .max - 1, count: 2), .max)
        let malformed: [String?] = [
            nil, "", "bytes */1000", "bytes 0-99/*", "bytes 0-99", "bytes -1-99/1000",
            "bytes 100-0/1000", "bytes 0-1000/1000", "bytes 0-99/0", "items 0-99/1000",
            "bytes 0-99/1000, 1-2/3", "bytes 0-99/1000 ", "bytes  0-99/1000",
            "bytes 0-98/1000", "bytes 1-100/1000", "bytes 0-100/1000",
            "bytes 0-99999999999999999999/1000",
        ]
        for range in malformed {
            XCTAssertNil(PlaybackRanges.fileSize(contentRange: range, offset: 0, count: 100), range ?? "nil")
        }
        XCTAssertNil(PlaybackRanges.fileSize(contentRange: "bytes 0-99/1000", offset: -1, count: 100))
        XCTAssertNil(PlaybackRanges.fileSize(contentRange: "bytes 0-99/1000", offset: 0, count: 0))
        XCTAssertNil(PlaybackRanges.fileSize(contentRange: "bytes 0-99/1000", offset: 0, count: -1))
        XCTAssertNil(PlaybackRanges.fileSize(contentRange: "bytes 0-0/1", offset: 1, count: 1))
    }

    func testBytesReadsKnownRangesAndRefusesTheGap() {
        let prefix = Data((0..<100).map { UInt8($0) })
        let suffix = Data((0..<50).map { UInt8(200 + $0 % 55) })
        let ranges = PlaybackRanges(size: 10_000, prefix: prefix, suffix: suffix)!

        XCTAssertEqual(ranges.bytes(offset: 0, count: 5), prefix[0..<5])
        XCTAssertEqual(ranges.bytes(offset: 95, count: 5), prefix[95..<100])
        XCTAssertEqual(ranges.bytes(offset: 9950, count: 50), suffix)
        XCTAssertEqual(ranges.bytes(offset: 9998, count: 100), suffix[48..<50])
        XCTAssertEqual(ranges.bytes(offset: 0, count: 0), Data())
        XCTAssertEqual(ranges.bytes(offset: 10_000, count: 10), Data())
        XCTAssertEqual(ranges.bytes(offset: .max, count: .max), Data())

        XCTAssertNil(ranges.bytes(offset: 98, count: 52))
        XCTAssertNil(ranges.bytes(offset: 100, count: 1))
        XCTAssertNil(ranges.bytes(offset: 9900, count: 10))
        XCTAssertNil(ranges.bytes(offset: 50, count: 100_000))
        XCTAssertNil(ranges.bytes(offset: -1, count: 1))
        XCTAssertNil(ranges.bytes(offset: 0, count: -1))
    }

    func testAdjacentSmallItemIsSeamlessAndValidatesSizes() {
        let whole = Data((0..<200).map { UInt8($0 % 251) })
        let ranges = PlaybackRanges(size: 200, prefix: whole[0..<100], suffix: whole[100..<200])!

        XCTAssertEqual(ranges.bytes(offset: 0, count: 200), whole)
        XCTAssertEqual(ranges.bytes(offset: 37, count: 150), whole[37..<187])
        XCTAssertEqual(ranges.bytes(offset: 0, count: 1000), whole)
        XCTAssertEqual(ranges.bytes(offset: 100, count: 100), whole[100..<200])
        XCTAssertEqual(ranges.bytes(offset: 200, count: 1), Data())

        XCTAssertNil(PlaybackRanges(size: -1, prefix: Data(), suffix: Data()))
        XCTAssertNil(PlaybackRanges(size: 100, prefix: whole[0..<101], suffix: Data()))
        XCTAssertNil(PlaybackRanges(size: 100, prefix: Data(), suffix: whole[0..<101]))
        XCTAssertNil(PlaybackRanges(size: 100, prefix: whole[0..<60], suffix: whole[0..<41]))
        XCTAssertNotNil(PlaybackRanges(size: 0, prefix: Data(), suffix: Data()))
    }

    func testSuffixSizeIsBoundedAndNeverOverlapsPrefix() {
        let minimum = 192 * 1024
        let maximum = 1_536 * 1024
        XCTAssertEqual(PlaybackRanges.suffixSize(fileSize: 1_000_000, duration: 3600), minimum)
        XCTAssertEqual(PlaybackRanges.suffixSize(fileSize: 100_000_000, duration: 10), maximum)
        XCTAssertEqual(PlaybackRanges.suffixSize(fileSize: 4_000_000, duration: 300), 216_667)

        XCTAssertEqual(PlaybackRanges.suffixSize(fileSize: 300_000, duration: 1), 300_000 - PlaybackRanges.prefixSize)
        XCTAssertEqual(PlaybackRanges.suffixSize(fileSize: Int64(PlaybackRanges.prefixSize), duration: 30), 0)
        XCTAssertEqual(PlaybackRanges.suffixSize(fileSize: 50_000, duration: 30), 0)
        XCTAssertEqual(PlaybackRanges.suffixSize(fileSize: Int64(PlaybackRanges.prefixSize) + 1, duration: 30), 1)
        XCTAssertEqual(PlaybackRanges.suffixSize(fileSize: 0, duration: 30), 0)
        XCTAssertEqual(PlaybackRanges.suffixSize(fileSize: -10, duration: 30), 0)

        for duration in [Double.nan, .infinity, -.infinity, 0, -1] {
            XCTAssertEqual(PlaybackRanges.suffixSize(fileSize: 1_000_000, duration: duration), minimum)
        }
        XCTAssertEqual(PlaybackRanges.suffixSize(fileSize: .max, duration: .leastNonzeroMagnitude), maximum)
    }
}
