import Foundation
import XCTest
@testable import ZayMusic

final class LogicTests: XCTestCase {
    func testRepeatedCatalogIDsRetainIdentityAcrossUnrelatedInserts() {
        let song = ["id": "a", "title": "Song"]
        let sameIDOtherKind = ["id": "a", "name": "Album", "browseKind": "albums"]
        let before = CatalogRow.entries([song, sameIDOtherKind, song], kind: "songs")
        let after = CatalogRow.entries([["id": "b"], song, sameIDOtherKind, song], kind: "songs")
        XCTAssertEqual(Set(before.map(\.id)).count, 3)
        XCTAssertEqual(before.map(\.id), after.dropFirst().map(\.id))
        XCTAssertEqual(after.map(\.index), [0, 1, 2, 3])
    }

    func testInvalidSectionRangesFallBackToTheWholeList() {
        let sections = CatalogSection.make([["title": "Broken", "start": 1, "count": Int.max]], rowCount: 2)
        XCTAssertEqual(sections.map(\.range), [0..<2])
    }
}
