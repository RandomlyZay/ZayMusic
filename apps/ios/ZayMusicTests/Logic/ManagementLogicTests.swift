import XCTest
@testable import ZayMusic

final class ManagementLogicTests: XCTestCase {
    // MARK: - Status text

    func testJobStatusWords() {
        XCTAssertEqual(jobStatusText(status: "queued", stage: "queued"), "Waiting")
        XCTAssertEqual(jobStatusText(status: "running", stage: "download"), "Downloading")
        XCTAssertEqual(jobStatusText(status: "running", stage: "downloading"), "Downloading")
        XCTAssertEqual(jobStatusText(status: "running", stage: "tag"), "Adding tags")
        XCTAssertEqual(jobStatusText(status: "running", stage: "loudness"), "Matching volume")
        XCTAssertEqual(jobStatusText(status: "running", stage: "move"), "Filing the song")
        XCTAssertEqual(jobStatusText(status: "running", stage: "scan"), "Updating your library")
        XCTAssertEqual(jobStatusText(status: "done", stage: "done"), "Done")
        XCTAssertEqual(jobStatusText(status: "done", stage: "existing"), "Already in your library")
        XCTAssertEqual(jobStatusText(status: "cancelled", stage: "cancelled"), "Cancelled")
        XCTAssertEqual(jobStatusText(status: "failed", stage: "failed"), "Failed")
        XCTAssertEqual(jobStatusText(status: "skipped"), "Skipped")
    }

    func testUnknownWordsBecomeWorking() {
        XCTAssertEqual(jobStatusText(status: "running", stage: "mystery"), "Working")
        XCTAssertEqual(jobStatusText(status: "running"), "Working")
        XCTAssertEqual(jobStatusText(status: "unexpected"), "Working")
        XCTAssertEqual(jobStatusText(status: ""), "Working")
        XCTAssertNil(jobStageText("mystery"))
        XCTAssertEqual(jobStageText(" Tag "), "Adding tags")
    }

    func testFailureKeepsTheReason() {
        XCTAssertEqual(jobStatusText(status: "failed", stage: "download", error: "Network unreachable"),
                       "Failed: Network unreachable")
        // A request that never reached the server explains itself in `stage`.
        XCTAssertEqual(jobStatusText(status: "failed", stage: "Queue request failed; retry when connected"),
                       "Failed: Queue request failed; retry when connected")
        XCTAssertEqual(jobStatusText(status: "error", error: "  Disk\nfull  "), "Failed: Disk full")
    }

    func testImportItemStatusSharesTheMapping() {
        XCTAssertEqual(jobStatusText(status: "pending"), "Waiting")
        XCTAssertEqual(jobStatusText(status: "downloading"), "Downloading")
        XCTAssertEqual(jobStatusText(status: "done"), "Done")
        XCTAssertEqual(jobStatusText(status: "skipped"), "Skipped")
        XCTAssertEqual(jobStatusText(status: "failed", error: "Track unavailable"), "Failed: Track unavailable")
    }

    func testReasonsAreCleanedAndCapped() {
        XCTAssertEqual(jobReasonText(nil), "")
        XCTAssertEqual(jobReasonText("  \n "), "")
        XCTAssertEqual(jobReasonText("  A\n\nB  "), "A B")
        let long = jobReasonText(String(repeating: "x", count: 400))
        XCTAssertEqual(long.count, 201)
        XCTAssertTrue(long.hasSuffix("…"))
    }

    // MARK: - Buckets and polling

    func testBucketsLineUpWithFiltersAndPolling() {
        for status in ["queued", "pending", "running", "downloading"] {
            XCTAssertEqual(jobBucket(status), "active")
            XCTAssertTrue(jobIsActive(status))
            XCTAssertFalse(jobNeedsAttention(status))
        }
        for status in ["failed", "cancelled", "error"] {
            XCTAssertEqual(jobBucket(status), "attention")
            XCTAssertTrue(jobNeedsAttention(status))
            XCTAssertFalse(jobIsActive(status))
        }
        XCTAssertFalse(jobIsActive("done"))
        XCTAssertFalse(jobIsActive(""))
        XCTAssertEqual(jobBucket(""), "done")
    }

    func testManagementActivityDecidesTheRefreshRate() {
        XCTAssertTrue(managementIsActive(kind: "jobs", rows: [["status": "running"], ["status": "done"]]))
        XCTAssertFalse(managementIsActive(kind: "jobs", rows: [["status": "done"]]))
        XCTAssertTrue(managementIsActive(kind: "imports", rows: [["pending": 2, "items": []]]))
        XCTAssertTrue(managementIsActive(kind: "imports", rows: [["pending": 0, "items": [["status": "downloading"]]]]))
        XCTAssertFalse(managementIsActive(kind: "imports", rows: [["pending": 0, "items": [["status": "done"]]]]))
        XCTAssertFalse(managementIsActive(kind: "youtubePlaylists", rows: [["count": 3]]))
    }

    // MARK: - Imports

    func testImportSummary() {
        XCTAssertEqual(importSummary(["total": 0, "done": 0, "failed": 0]), "No songs yet")
        XCTAssertEqual(importSummary([:]), "No songs yet")
        XCTAssertEqual(importSummary(["total": 1, "done": 1, "failed": 0]), "1 song added")
        XCTAssertEqual(importSummary(["total": 5, "done": 5, "failed": 0]), "5 songs added")
        XCTAssertEqual(importSummary(["total": 5, "done": 3, "failed": 0]), "3 of 5 added")
        XCTAssertEqual(importSummary(["total": 5, "done": 3, "failed": 1]), "3 of 5 added · 1 failed")
        XCTAssertEqual(importSummary(["total": "5", "done": "2", "failed": "3"]), "2 of 5 added · 3 failed")
    }

    func testImportProgressOnlyWhileIncomplete() {
        XCTAssertNil(importProgress(["total": 0, "done": 0]))
        XCTAssertNil(importProgress(["total": 4, "done": 4]))
        XCTAssertEqual(importProgress(["total": 4, "done": 1]) ?? -1, 0.25, accuracy: 0.0001)
    }

    func testFailedTracksComeFirstInPlaylistOrder() {
        let tracks: [[String: Any]] = [
            ["videoId": "a", "status": "done", "position": 1],
            ["videoId": "b", "status": "failed", "position": 4],
            ["videoId": "c", "status": "pending", "position": 2],
            ["videoId": "d", "status": "failed", "position": 3],
            ["videoId": "e", "status": "downloading", "position": 0],
        ]
        XCTAssertEqual(sortedImportTracks(tracks).compactMap { $0["videoId"] as? String }, ["d", "b", "e", "c", "a"])
    }

    func testTrackOrderIsStableWithoutPositions() {
        let tracks: [[String: Any]] = [
            ["videoId": "a", "status": "failed"],
            ["videoId": "b", "status": "failed"],
            ["videoId": "c", "status": "done"],
        ]
        XCTAssertEqual(sortedImportTracks(tracks).compactMap { $0["videoId"] as? String }, ["a", "b", "c"])
        XCTAssertEqual(importTrackRank("failed"), 0)
        XCTAssertEqual(importTrackRank("done"), 4)
        XCTAssertEqual(importTrackRank("something"), 5)
    }

    func testYouTubePlaylistArtworkUsesTheLastThumbnail() {
        XCTAssertEqual(youtubeArtworkURL(["thumbnails": [["url": "small"], ["url": "large"]]]), "large")
        XCTAssertNil(youtubeArtworkURL(["thumbnails": [["url": ""]]]))
        XCTAssertNil(youtubeArtworkURL(["thumbnails": [["width": 10]]]))
        XCTAssertNil(youtubeArtworkURL([:]))
    }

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
        XCTAssertEqual(managementCount(edits["year"]), 2020)
        XCTAssertNil(edits["artist"])
    }
}
