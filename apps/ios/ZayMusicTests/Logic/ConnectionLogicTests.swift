import XCTest
@testable import ZayMusic

final class ConnectionLogicTests: XCTestCase {
    func testStatusLineNeverClaimsConnectedWhenTheServerIsGone() {
        XCTAssertEqual(connectionStatus(reachable: false, youtube: ["configured": true, "verified": true]),
                       ConnectionStatus(level: .unreachable, text: "Can't reach server"))
        XCTAssertTrue(connectionStatus(reachable: false, youtube: [:]).attention)
    }

    func testStatusLineNamesYouTubeProblems() {
        XCTAssertEqual(connectionStatus(reachable: true, youtube: ["configured": false]),
                       ConnectionStatus(level: .attention, text: "YouTube Music not connected"))
        XCTAssertEqual(connectionStatus(reachable: true, youtube: ["configured": true, "verified": false]),
                       ConnectionStatus(level: .attention, text: "YouTube Music needs attention"))
        XCTAssertEqual(connectionStatus(reachable: true, youtube: ["configured": true, "verified": true]),
                       ConnectionStatus(level: .connected, text: "Connected"))
        XCTAssertFalse(connectionStatus(reachable: true, youtube: ["configured": true, "verified": true]).attention)
    }

    func testCheckingIsNotAnAlarm() {
        let checking = ConnectionStatus()
        XCTAssertEqual(checking.level, .checking)
        XCTAssertFalse(checking.attention)
    }

    func testConnectMessagesArePlainAndNeverEchoTheAddress() {
        XCTAssertEqual(ServerConnectOutcome.connected(imports: true).message, "Connected.")
        XCTAssertEqual(ServerConnectOutcome.invalidAddress.message, "Use an HTTP(S) address without a username or password.")
        XCTAssertFalse(ServerConnectOutcome.connected(imports: true).message.contains("http"))
        XCTAssertFalse(ServerConnectOutcome.unreachable.message.contains("http"))
    }

    func testOnlyConnectedOutcomesAreSuccesses() {
        XCTAssertTrue(ServerConnectOutcome.connected(imports: false).succeeded)
        XCTAssertTrue(ServerConnectOutcome.alreadyConnected.succeeded)
        XCTAssertFalse(ServerConnectOutcome.invalidAddress.succeeded)
        XCTAssertFalse(ServerConnectOutcome.unreachable.succeeded)
        XCTAssertFalse(ServerConnectOutcome.unavailable.succeeded)
    }
}
