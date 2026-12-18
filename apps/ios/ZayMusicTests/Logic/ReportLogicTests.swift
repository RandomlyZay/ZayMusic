import XCTest
@testable import ZayMusic

final class ReportLogicTests: XCTestCase {
    func testErrorRingKeepsLastTwentyOldestFirstWithStacks() {
        let log = ReportLog()
        for index in 0..<25 {
            log.recordError("failure \(index)", type: "error",
                            stack: ["frame-\(index)"], at: Date(timeIntervalSince1970: Double(index)))
        }
        let entries = log.snapshot()
        XCTAssertEqual(entries.count, 20)
        XCTAssertEqual(entries.first?["message"] as? String, "failure 5")
        XCTAssertEqual(entries.last?["message"] as? String, "failure 24")
        XCTAssertEqual(entries.first?["stack"] as? [String], ["frame-5"])
        XCTAssertEqual(entries.first?["type"] as? String, "error")
        XCTAssertTrue((entries.first?["timestamp"] as? String ?? "").contains("T"))
    }

    func testReportPayloadHasEveryRequiredFieldAndDataURLScreenshot() throws {
        let timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 5 * 3600 + 30 * 60))
        let png = Data([0x89, 0x50, 0x4e, 0x47])
        let report = ReportBuilder.makeReport(
            id: "report-1",
            createdAt: Date(timeIntervalSince1970: 0),
            timeZone: timeZone,
            build: "deadbeef",
            platform: "iOS 27.2",
            userAgent: "ZayMusic/deadbeef (iOS 27.2)",
            viewport: ["width": 402, "height": 874],
            devicePixelRatio: 3,
            screen: "Settings · Report a problem sheet",
            uiState: ["current_track": ["title": "Fixture song"],
                      "search_text": "fixture search",
                      "labels": [["name": "Fixture label"]]],
            note: "Playback stopped.",
            errors: [["type": "error", "message": "boom", "stack": ["frame"]]],
            requests: [["method": "GET", "path": "/api/fetch/search?q=fixture", "status": 200,
                        "duration_ms": 4, "error": NSNull()]],
            screenshotPNG: png
        )
        XCTAssertEqual(report["created_at"] as? String, "1970-01-01T05:30:00.000+05:30")
        XCTAssertEqual(report["app"] as? String, "ZayMusic")
        XCTAssertEqual(report["build"] as? String, "deadbeef")
        XCTAssertEqual(report["device_pixel_ratio"] as? Double, 3)
        XCTAssertEqual(report["screenshot"] as? String, "data:image/png;base64,iVBORw==")
        XCTAssertNoThrow(try ReportBuilder.sendBody(report))
        let body = try ReportBuilder.sendBody(report)
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        for key in ["id", "created_at", "app", "build", "platform", "user_agent", "viewport",
                    "device_pixel_ratio", "screen", "ui_state", "note", "recent_errors",
                    "recent_requests", "screenshot"] {
            XCTAssertNotNil(decoded[key], "missing \(key)")
        }
        XCTAssertEqual(ReportBuilder.endpointURL(server: "https://host:8445/")?.absoluteString,
                       "https://host:8445/api/agent-reports")
        XCTAssertNil(ReportBuilder.endpointURL(server: "not a server"))
    }

    func testSendGateSendsOnceAndIgnoresLateRepliesAfterClose() {
        let gate = ReportSendGate()
        XCTAssertTrue(gate.begin())
        XCTAssertFalse(gate.begin(), "a second tap while sending is ignored")
        gate.close()
        XCTAssertNil(gate.receive(success: true), "a late reply after closing is ignored")
        XCTAssertEqual(gate.phase, .sending)
        XCTAssertFalse(gate.begin(), "a closed sheet cannot send again")

        let failed = ReportSendGate()
        XCTAssertTrue(failed.begin())
        XCTAssertEqual(failed.receive(success: false), .failed)
        XCTAssertTrue(failed.begin(), "a failed send can be retried")
        XCTAssertEqual(failed.receive(success: true), .sent)
        XCTAssertFalse(failed.begin(), "a sent report is not posted twice")
    }
}
