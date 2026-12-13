import Foundation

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
