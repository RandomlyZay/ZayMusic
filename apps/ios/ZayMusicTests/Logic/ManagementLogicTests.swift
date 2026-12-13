import XCTest
@testable import ZayMusic

final class ManagementLogicTests: XCTestCase {

    // MARK: - Tag editor

    func testTagDraftReadsExistingTags() {
        let draft = tagDraft(from: ["title": " Dawn ", "artist": "Mira", "album": "Morning", "genre": "Folk",
                                    "track": 3, "year": NSNumber(value: 2019)])
        XCTAssertEqual(draft, TagDraft(title: "Dawn", artist: "Mira", album: "Morning", genre: "Folk", track: "3", year: "2019"))
        XCTAssertEqual(tagDraft(from: ["track": NSNull()]).track, "")
        XCTAssertEqual(tagDraft(from: ["track": "7"]).track, "7")
        XCTAssertEqual(tagDraft(from: ["track": 0]).track, "")
        XCTAssertEqual(tagDraft(from: ["year": "not a year"]).year, "")
        XCTAssertEqual(tagDraft(from: [:]).title, "")
        XCTAssertEqual(tagNumberText(nil), "")
    }

    func testYearValidation() {
        XCTAssertNil(tagYearProblem(""))
        XCTAssertNil(tagYearProblem("   "))
        XCTAssertNil(tagYearProblem("2019"))
        XCTAssertNil(tagYearProblem(" 1999 "))
        XCTAssertNotNil(tagYearProblem("19"))
        XCTAssertNotNil(tagYearProblem("20199"))
        XCTAssertNotNil(tagYearProblem("20x9"))
        XCTAssertNotNil(tagYearProblem("٢٠١٩"), "Non-ASCII digits are not a year")
        XCTAssertEqual(tagYearProblem("19"), "Enter a year like 2019")
    }

    func testTrackValidation() {
        XCTAssertNil(tagTrackProblem(""))
        XCTAssertNil(tagTrackProblem("1"))
        XCTAssertNil(tagTrackProblem("999"))
        XCTAssertEqual(tagTrackProblem("0"), "Enter a track number from 1 to 999")
        XCTAssertEqual(tagTrackProblem("1000"), "Enter a track number from 1 to 999")
        XCTAssertEqual(tagTrackProblem("4a"), "Enter a track number like 3")
        XCTAssertEqual(tagTrackProblem("-2"), "Enter a track number like 3")
    }

    func testDraftValidityAndChanges() {
        var draft = TagDraft(title: "Dawn")
        XCTAssertNil(draft.titleProblem)
        XCTAssertFalse(draft.isChanged(from: TagDraft(title: " Dawn ")), "Trimming is not an edit")
        draft.title = "  "
        XCTAssertEqual(draft.titleProblem, "A title is required.")
        XCTAssertEqual(TagDraft(title: "Dawn", track: "0").trackProblem, "Enter a track number from 1 to 999")
        XCTAssertNil(TagDraft(title: "Dawn", track: "0").yearProblem)
        let numbered = TagDraft(title: "Dawn", year: "2019")
        XCTAssertNil(numbered.yearProblem)
        XCTAssertTrue(numbered.isChanged(from: TagDraft(title: "Dawn")))
    }

    func testSaveNeedsAValidChange() {
        let original = TagDraft(title: "Dawn", track: "3", year: "85")
        XCTAssertFalse(original.canSave(from: original), "No change means nothing to save")

        var draft = original
        draft.title = "Dawn (Live)"
        XCTAssertTrue(draft.canSave(from: original), "An old two-digit year left alone doesn't block another edit")

        draft.year = "2020"
        XCTAssertTrue(draft.canSave(from: original))
        draft.year = "19"
        XCTAssertFalse(draft.canSave(from: original), "An edited invalid year blocks saving")

        var blankTitle = original
        blankTitle.title = " "
        XCTAssertFalse(blankTitle.canSave(from: original))
    }

    func testProblemsOnlyShowForEditedFields() {
        let original = TagDraft(title: "Dawn", track: "3", year: "85")
        XCTAssertTrue(tagProblems(original: original, draft: original).isEmpty)

        var draft = original
        draft.year = "19"
        XCTAssertEqual(tagProblems(original: original, draft: draft).year, "Enter a year like 2019")
        XCTAssertNil(tagProblems(original: original, draft: draft).title)

        draft = original
        draft.track = "abc"
        XCTAssertEqual(tagProblems(original: original, draft: draft).track, "Enter a track number like 3")
        XCTAssertNil(tagProblems(original: original, draft: draft).year, "The untouched year stays quiet")

        draft = original
        draft.title = " "
        XCTAssertEqual(tagProblems(original: original, draft: draft).title, "A title is required.")
    }

    func testEditsOnlyCarryWhatChanged() {
        let original = TagDraft(title: "Dawn", artist: "Mira", track: "3", year: "2019")
        XCTAssertTrue(tagEditChanges(original: original, draft: original).isEmpty)
        XCTAssertTrue(tagEditChanges(original: original, draft: TagDraft(title: " Dawn ", artist: "Mira",
                                                                       track: "3", year: "2019")).isEmpty,
                      "Trimming alone is not an edit")

        var draft = original
        draft.title = "Dawn (Remastered)"
        XCTAssertEqual(tagEditChanges(original: original, draft: draft) as? [String: String], ["title": "Dawn (Remastered)"])

        // A row without an album never clears the album just because the field is blank.
        draft = original
        draft.album = ""
        XCTAssertNil(tagEditChanges(original: original, draft: draft)["album"])
        XCTAssertEqual(tagEditChanges(original: TagDraft(title: "Dawn", album: "Morning"), draft: TagDraft(title: "Dawn"))["album"] as? String, "")

        draft = original
        draft.track = ""
        draft.year = "2020"
        let edits = tagEditChanges(original: original, draft: draft)
        XCTAssertTrue(edits["track"] is NSNull, "Blank clears the track number")
        XCTAssertEqual(edits["year"] as? Int, 2020)
        XCTAssertNil(edits["artist"])
    }
}
