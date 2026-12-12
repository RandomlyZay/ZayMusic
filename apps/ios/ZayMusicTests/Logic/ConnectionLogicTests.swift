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

    func testEitherWorkingSessionAllowsImportsWithoutPrompting() {
        let cases: [[String: Any]] = [
            ["configured": true, "verified": true],
            ["configured": false, "oauth": ["connected": true]],
            ["configured": true, "verified": false, "browser": "signed_out", "lastReloginState": "needs_human",
             "oauth": ["connected": true]],
        ]
        for youtube in cases {
            XCTAssertEqual(connectionStatus(reachable: true, youtube: youtube), ConnectionStatus(level: .connected, text: "Connected"))
            XCTAssertTrue(youtubeAttention(youtube, accessDenied: true).isEmpty)
        }
    }

    func testCheckingIsNotAnAlarm() {
        let checking = ConnectionStatus()
        XCTAssertEqual(checking.level, .checking)
        XCTAssertFalse(checking.attention)
    }

    func testOnlyTheProductionGatewayCanAdvertiseTheManagedBrowser() {
        let browser = "https://fedora-server.tailfc5dc.ts.net:8446/vnc.html"
        XCTAssertEqual(managedBrowserURL(["remoteBrowserUrl": browser])?.absoluteString, browser)
        for invalid in ["https://other.invalid:8446", "https://user@fedora-server.tailfc5dc.ts.net:8446",
                        "http://fedora-server.tailfc5dc.ts.net:8446", browser + "?redirect=elsewhere", defaultServerAddress] {
            XCTAssertNil(managedBrowserURL(["remoteBrowserUrl": invalid]))
        }
        XCTAssertNil(managedBrowserURL([:]))
    }
}
