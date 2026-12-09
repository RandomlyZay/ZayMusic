import Foundation

// MARK: - Job and import status
//
// ZayFetch sends raw status and stage words. The screens show plain language, so every
// string is mapped here, once, with tests. Unknown values must never leak to the screen.

private func managementWord(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
}

/// The stage a job is in while it runs: download, tagging, filing and so on.
/// Nil when the server sent a word this app doesn't know.
func jobStageText(_ stage: String) -> String? {
    switch managementWord(stage) {
    case "queued", "pending", "waiting": return "Waiting"
    case "download", "downloading": return "Downloading"
    case "tag", "tagging": return "Adding tags"
    case "loudness", "normalize", "normalizing": return "Matching volume"
    case "move", "moving": return "Filing the song"
    case "scan", "scanning": return "Updating your library"
    case "existing": return "Already in your library"
    case "done", "complete", "completed", "finished": return "Done"
    case "cancelled", "canceled": return "Cancelled"
    case "failed", "error", "failure": return "Failed"
    case "skipped": return "Skipped"
    default: return nil
    }
}

/// One clean line from a server message: single spaces, no newlines, not endlessly long.
func jobReasonText(_ raw: String?) -> String {
    guard let raw else { return "" }
    let collapsed = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    guard !collapsed.isEmpty else { return "" }
    return collapsed.count > 200 ? String(collapsed.prefix(200)).trimmingCharacters(in: .whitespaces) + "…" : collapsed
}

/// Why a job failed. Jobs waiting to be sent carry their explanation in `stage`.
func jobFailureReason(error: String?, stage: String) -> String {
    let reason = jobReasonText(error)
    if !reason.isEmpty { return reason }
    let text = jobReasonText(stage)
    guard !text.isEmpty, jobStageText(text) == nil,
          !["failed", "error", "failure"].contains(managementWord(text)) else { return "" }
    return text
}

/// The plain status line for a job or an import item. Unknown words become "Working".
func jobStatusText(status: String, stage: String = "", error: String? = nil) -> String {
    let word = managementWord(status)
    let detail = jobStageText(stage)
    switch word {
    case "queued", "pending", "waiting":
        return "Waiting"
    case "running", "downloading", "active", "in_progress", "in-progress", "started", "working":
        return detail ?? jobStageText(word) ?? "Working"
    case "done", "complete", "completed", "success", "succeeded", "finished":
        // "existing" says the song was already in the library, which is worth telling.
        return detail == "Already in your library" ? "Already in your library" : "Done"
    case "failed", "error", "failure":
        let reason = jobFailureReason(error: error, stage: stage)
        return reason.isEmpty ? "Failed" : "Failed: \(reason)"
    case "cancelled", "canceled":
        return "Cancelled"
    case "skipped":
        return "Skipped"
    default:
        return "Working"
    }
}

/// Matches the Jobs filters in `jobBucket`, so polling and chips always agree.
func jobIsActive(_ status: String) -> Bool { jobBucket(status) == "active" }
func jobNeedsAttention(_ status: String) -> Bool { jobBucket(status) == "attention" }

/// A JSON number, a numeric string or nothing, without trusting the caller's cast.
func managementCount(_ value: Any?) -> Int {
    if let number = value as? Int { return number }
    if let number = value as? NSNumber { return number.intValue }
    if let text = value as? String, let number = Int(text) { return number }
    return 0
}

/// Whether a management page has work worth a closer look, which sets how often it refreshes.
func managementIsActive(kind: String, rows: [[String: Any]]) -> Bool {
    switch kind {
    case "jobs":
        return rows.contains { jobIsActive($0["status"] as? String ?? "") }
    case "imports":
        return rows.contains { row in
            if managementCount(row["pending"]) > 0 { return true }
            let items = row["items"] as? [[String: Any]] ?? []
            return items.contains { jobIsActive($0["status"] as? String ?? "") }
        }
    default:
        return false
    }
}

// MARK: - Imports

/// "3 of 5 songs added · 1 failed", or "5 songs added" when the import is complete.
func importSummary(_ row: [String: Any]) -> String {
    let total = managementCount(row["total"])
    let done = managementCount(row["done"])
    let failed = managementCount(row["failed"])
    guard total > 0 else { return "No songs yet" }
    if failed == 0 && done >= total { return total == 1 ? "1 song added" : "\(total) songs added" }
    var parts = ["\(done) of \(total) added"]
    if failed > 0 { parts.append(failed == 1 ? "1 failed" : "\(failed) failed") }
    return parts.joined(separator: " · ")
}

/// Fraction of an import that is done, nil when there is nothing left to show.
func importProgress(_ row: [String: Any]) -> Double? {
    let total = managementCount(row["total"])
    let done = managementCount(row["done"])
    guard total > 0, done < total else { return nil }
    return min(1, max(0, Double(done) / Double(total)))
}

/// Failed tracks first, then the ones still downloading, then the rest, each in playlist order.
func importTrackRank(_ status: String) -> Int {
    switch managementWord(status) {
    case "failed", "error": return 0
    case "downloading", "running": return 1
    case "pending", "queued": return 2
    case "skipped": return 3
    case "done", "complete", "completed": return 4
    default: return 5
    }
}

func sortedImportTracks(_ tracks: [[String: Any]]) -> [[String: Any]] {
    func position(_ track: [String: Any], index: Int) -> Int {
        present(track["position"]) ? managementCount(track["position"]) : index
    }
    return tracks.enumerated().sorted { left, right in
        let leftRank = importTrackRank(left.element["status"] as? String ?? "")
        let rightRank = importTrackRank(right.element["status"] as? String ?? "")
        if leftRank != rightRank { return leftRank < rightRank }
        let leftPosition = position(left.element, index: left.offset)
        let rightPosition = position(right.element, index: right.offset)
        return leftPosition != rightPosition ? leftPosition < rightPosition : left.offset < right.offset
    }.map(\.element)
}

/// The last (largest) thumbnail the server listed for a YouTube playlist.
func youtubeArtworkURL(_ row: [String: Any]) -> String? {
    let thumbnails = row["thumbnails"] as? [[String: Any]] ?? []
    let urls = thumbnails.compactMap { thumbnail -> String? in
        guard let url = thumbnail["url"] as? String, !url.isEmpty else { return nil }
        return url
    }
    return urls.last
}

// MARK: - Tag editor

/// The six editable tag fields, as the text the form shows.
struct TagDraft: Equatable {
    var title = ""
    var artist = ""
    var album = ""
    var genre = ""
    var track = ""
    var year = ""
}

func tagText(_ value: Any?) -> String {
    guard let text = value as? String else { return "" }
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// A positive whole number as text; unset, zero and junk all read as blank.
func tagNumberText(_ value: Any?) -> String {
    if let number = value as? Int { return number > 0 ? String(number) : "" }
    if let number = value as? NSNumber {
        let int = number.intValue
        return int > 0 ? String(int) : ""
    }
    guard let text = value as? String else { return "" }
    return Int(text.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0 > 0 ? String($0) : nil } ?? ""
}

func tagDraft(from song: [String: Any]) -> TagDraft {
    TagDraft(title: tagText(song["title"]), artist: tagText(song["artist"]), album: tagText(song["album"]),
             genre: tagText(song["genre"]), track: tagNumberText(song["track"]), year: tagNumberText(song["year"]))
}

/// Only digits that a server reading ASCII accepts: "٤" and "4a" are not numbers.
private func tagDigits(_ text: String) -> Int? {
    guard !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isWholeNumber }) else { return nil }
    return Int(text)
}

/// Blank clears the year. Anything else must be a year the server would accept (1000–9999).
func tagYearProblem(_ text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    guard let value = tagDigits(trimmed), (1000...9999).contains(value) else { return "Enter a year like 2019" }
    return nil
}

/// Blank clears the track number. Anything else must be 1–999; zero is not "clear" here.
func tagTrackProblem(_ text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    guard let value = tagDigits(trimmed) else { return "Enter a track number like 3" }
    guard (1...999).contains(value) else { return "Enter a track number from 1 to 999" }
    return nil
}

extension TagDraft {
    var trackProblem: String? { tagTrackProblem(track) }
    var yearProblem: String? { tagYearProblem(year) }
    var titleProblem: String? { tagText(title).isEmpty ? "A title is required." : nil }

    /// Trimming is applied on save, so " Dawn " and "Dawn" are the same tag.
    var normalized: TagDraft {
        TagDraft(title: tagText(title), artist: tagText(artist), album: tagText(album), genre: tagText(genre),
                 track: track.trimmingCharacters(in: .whitespacesAndNewlines),
                 year: year.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func isChanged(from other: TagDraft) -> Bool { normalized != other.normalized }

    /// Save is enabled only when something changed and every changed field is valid.
    func canSave(from original: TagDraft) -> Bool {
        !tagEditChanges(original: original, draft: self).isEmpty
            && tagProblems(original: original, draft: self).isEmpty
    }
}

/// Inline problems for the fields the user actually edited, so an old odd value they
/// left alone neither worries them nor blocks saving another field.
struct TagProblems {
    var title: String?
    var track: String?
    var year: String?

    var isEmpty: Bool { title == nil && track == nil && year == nil }
}

func tagProblems(original: TagDraft, draft: TagDraft) -> TagProblems {
    let changed = tagEditChanges(original: original, draft: draft)
    return TagProblems(title: changed["title"] != nil ? draft.titleProblem : nil,
                       track: changed["track"] != nil ? draft.trackProblem : nil,
                       year: changed["year"] != nil ? draft.yearProblem : nil)
}

/// Only the fields the user changed. A row that arrived without a tag never clears it by accident,
/// and a field they blanked is sent as an empty value, which clears it.
func tagEditChanges(original: TagDraft, draft: TagDraft) -> [String: Any] {
    let before = original.normalized
    let after = draft.normalized
    var edits: [String: Any] = [:]
    if before.title != after.title { edits["title"] = after.title }
    if before.artist != after.artist { edits["artist"] = after.artist }
    if before.album != after.album { edits["album"] = after.album }
    if before.genre != after.genre { edits["genre"] = after.genre }
    if before.track != after.track { edits["track"] = Int(after.track) ?? NSNull() }
    if before.year != after.year { edits["year"] = Int(after.year) ?? NSNull() }
    return edits
}
