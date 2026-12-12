import XCTest
@testable import ZayMusic

final class ServerDirectoryTests: XCTestCase {
    private let root = URL(fileURLWithPath: "/app/ZayMusic", isDirectory: true)

    func testOriginIgnoresCaseDefaultPortsAndPaths() {
        XCTAssertEqual(serverOriginKey("https://Devbox.Example:443/Music/"), "https://devbox.example")
        XCTAssertEqual(serverOriginKey("http://host:80"), "http://host")
        XCTAssertEqual(serverOriginKey("http://host:8445/"), "http://host:8445")
        XCTAssertEqual(serverOriginKey("  https://host  "), "https://host")
        XCTAssertEqual(serverOriginKey("https://host/music"), "https://host")
    }

    func testOriginRejectsWhatTheCoreRejects() {
        XCTAssertNil(serverOriginKey("https://user:secret@host"))
        XCTAssertNil(serverOriginKey("https://host/?a=1"))
        XCTAssertNil(serverOriginKey("ftp://host"))
        XCTAssertNil(serverOriginKey("not a url"))
        XCTAssertNil(serverOriginKey(""))
    }

    func testDirectoryKeyKeepsThePathSoServersNeverCollide() {
        XCTAssertEqual(serverDirectoryKey("https://host:443/Music//"), "https://host/Music")
        XCTAssertNotEqual(serverDirectoryKey("https://host"), serverDirectoryKey("https://host/music"))
        XCTAssertNotEqual(serverDirectoryKey("https://host:8445"), serverDirectoryKey("https://host:8446"))
        XCTAssertNotEqual(serverDirectoryKey("http://host"), serverDirectoryKey("https://host"))
    }

    func testSlugIsSafeStableAndUnique() {
        let slug = serverDirectorySlug("https://devbox.example:8445")
        XCTAssertEqual(slug, serverDirectorySlug("https://devbox.example:8445"))
        XCTAssertTrue(slug.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
        XCTAssertFalse(slug.hasPrefix("-"))
        XCTAssertNotEqual(serverDirectorySlug("https://host:8445"), serverDirectorySlug("https://host:8446"))
        XCTAssertNotEqual(serverDirectorySlug("https://host/music"), serverDirectorySlug("https://host/film"))
    }

    func testLegacyOwnerKeepsTheExistingDirectoryAfterSwitchingAwayAndBack() {
        let legacy = "https://one.example:8445"
        let other = "https://two.example:8445"

        XCTAssertEqual(serverDataDirectory(root: root, server: legacy, legacyOwner: legacy), root)
        let moved = serverDataDirectory(root: root, server: other, legacyOwner: legacy)
        XCTAssertEqual(moved, root.appendingPathComponent("servers", isDirectory: true).appendingPathComponent(serverDirectorySlug(other), isDirectory: true))
        XCTAssertNotEqual(moved, root)
        // Coming back must land on the same directory the server had all along.
        XCTAssertEqual(serverDataDirectory(root: root, server: legacy, legacyOwner: legacy), root)
        XCTAssertEqual(serverDataDirectory(root: root, server: other, legacyOwner: legacy), moved)
    }

    func testEachServerGetsOneDirectory() {
        let legacy = "https://one.example:8445"
        let first = serverDataDirectory(root: root, server: "https://two.example", legacyOwner: legacy)
        let second = serverDataDirectory(root: root, server: "https://three.example", legacyOwner: legacy)
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(first.path.hasPrefix(root.appendingPathComponent("servers").path))
    }

    func testMissingOwnerAndInvalidAddressesFallBackToTheRoot() {
        XCTAssertEqual(serverDataDirectory(root: root, server: "https://host", legacyOwner: nil), root)
        XCTAssertEqual(serverDataDirectory(root: root, server: "not a url", legacyOwner: "https://host"), root)
    }

    func testLegacyOwnerPinsTodaysServer() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: serverLegacyOwnerKey)
        defaults.set("https://one.example:8445", forKey: "server")
        XCTAssertEqual(serverLegacyOwner(defaults), "https://one.example:8445")

        // A later switch changes the configured server but must not move the pinned directory.
        defaults.set("https://two.example:8445", forKey: "server")
        XCTAssertEqual(serverLegacyOwner(defaults), "https://one.example:8445")

        defaults.removeObject(forKey: serverLegacyOwnerKey)
        defaults.removeObject(forKey: "server")
    }

    func testProductionReusesTheDevboxCatalogAndIgnoresTheOldAddress() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(previousServerAddress, forKey: "server")
        XCTAssertEqual(configuredServer(defaults), "https://fedora-server.tailfc5dc.ts.net:8445")
        XCTAssertNil(defaults.string(forKey: "server"))
        XCTAssertEqual(productionDataDirectory(root: root, legacyOwner: serverLegacyOwner(defaults)), root)
        XCTAssertEqual(serverLegacyOwner(defaults), previousServerAddress)
    }

    func testProductionReusesNestedDevboxDataWithoutOpeningAnUnrelatedCatalog() throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let other = "https://other.invalid"
        let previous = serverDataDirectory(root: parent, server: previousServerAddress, legacyOwner: other)
        let fresh = productionDataDirectory(root: parent, legacyOwner: other)
        XCTAssertNotEqual(fresh, parent)
        XCTAssertNotEqual(fresh, previous)
        try FileManager.default.createDirectory(at: previous, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        try Data().write(to: previous.appendingPathComponent("catalog.sqlite"))
        XCTAssertEqual(productionDataDirectory(root: parent, legacyOwner: other), previous)
    }
}
