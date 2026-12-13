import XCTest
@testable import ZayMusic

final class ConnectionLogicTests: XCTestCase {
    func testStatusLineNeverClaimsConnectedWhenTheServerIsGone() {
        XCTAssertEqual(connectionStatus(reachable: false, youtube: ["configured": true, "verified": true]),
                       ConnectionStatus(level: .unreachable, text: "Can't reach server"))
        XCTAssertTrue(connectionStatus(reachable: false, youtube: [:]).attention)
    }

    func testMissingCookiesAreNotAnAlarm() {
        for youtube: [String: Any] in [[:], ["configured": false], ["configured": true, "verified": false]] {
            XCTAssertFalse(connectionStatus(reachable: true, youtube: youtube).attention)
        }
    }

    func testEitherWorkingSessionCountsAsConnected() {
        let cases: [[String: Any]] = [
            ["configured": true, "verified": true],
            ["configured": false, "oauth": ["connected": true]],
            ["configured": true, "verified": false, "browser": "signed_out", "lastReloginState": "needs_human",
             "oauth": ["connected": true]],
        ]
        for youtube in cases {
            XCTAssertEqual(connectionStatus(reachable: true, youtube: youtube), ConnectionStatus(level: .connected, text: "Connected"))
        }
    }

    func testCheckingIsNotAnAlarm() {
        let checking = ConnectionStatus()
        XCTAssertEqual(checking.level, .checking)
        XCTAssertFalse(checking.attention)
    }
}
