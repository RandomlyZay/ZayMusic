import SwiftUI

/// Stock form over the core's `editTags`, with metadata candidates from `metadataLookup`.
/// Edits can't be swiped away unnoticed, and a bad year or track number never clears a tag.
struct TagEditorSheet: View {
    @EnvironmentObject var music: Music
    @Environment(\.dismiss) private var dismiss
    let song: [String: Any]
    @State private var draft: TagDraft
    @State private var original: TagDraft
    @State private var saving = false
    @State private var confirmDiscard = false

    init(song: [String: Any]) {
        self.song = song
        let value = tagDraft(from: song)
        _draft = State(initialValue: value)
        _original = State(initialValue: value)
    }

    private var edited: Bool { draft.isChanged(from: original) }
    private var problems: TagProblems { tagProblems(original: original, draft: draft) }

    var body: some View {
        NavigationStack {
            Form {
                TagTextSection(draft: $draft, titleProblem: problems.title)
                TagNumbersSection(draft: $draft, trackProblem: problems.track, yearProblem: problems.year)
                TagLookupSection(artist: original.artist, title: original.title) { apply($0) }
            }
            .disabled(saving)
            .navigationTitle("Edit tags")
            .navigationBarTitleDisplayMode(.inline)
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { cancel() }
                        .disabled(saving)
                        .accessibilityIdentifier("tag-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView()
                    } else {
                        Button("Save") { Task { await save() } }
                            .disabled(!draft.canSave(from: original))
                            .accessibilityIdentifier("tag-save")
                    }
                }
            }
            .confirmationDialog("Discard changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("Discard", role: .destructive) { dismiss() }
                Button("Keep editing", role: .cancel) {}
            }
        }
        .presentationDetents([.large])
        .interactiveDismissDisabled(edited || saving)
    }

    private func apply(_ candidate: [String: Any]) {
        for (key, field) in [("title", $draft.title), ("artist", $draft.artist), ("album", $draft.album), ("genre", $draft.genre)] {
            if let value = candidate[key] as? String, !value.isEmpty { field.wrappedValue = value }
        }
        if let value = candidate["year"] as? NSNumber, value.intValue > 0 { draft.year = "\(value.intValue)" }
        if let value = candidate["track"] as? NSNumber, value.intValue > 0 { draft.track = "\(value.intValue)" }
    }

    private func cancel() {
        if edited { confirmDiscard = true } else { dismiss() }
    }

    private func save() async {
        guard draft.canSave(from: original), !saving else { return }
        saving = true
        defer { saving = false }
        // Only changed fields: a tag this row didn't carry, left untouched, must not be cleared.
        let edits = tagEditChanges(original: original, draft: draft)
        guard !edits.isEmpty else { dismiss(); return }
        if await music.library("editTags", item: song, kind: "songs", extra: ["edits": edits]) { dismiss() }
    }
}

private struct TagTextSection: View {
    @Binding var draft: TagDraft
    let titleProblem: String?

    var body: some View {
        Section {
            TextField("Title", text: $draft.title).accessibilityIdentifier("tag-title")
            TextField("Artist", text: $draft.artist).accessibilityIdentifier("tag-artist")
            TextField("Album", text: $draft.album).accessibilityIdentifier("tag-album")
            TextField("Genre", text: $draft.genre).accessibilityIdentifier("tag-genre")
        } header: {
            Text("Song")
        } footer: {
            if let titleProblem {
                Text(titleProblem).foregroundStyle(.red)
            }
        }
    }
}

private struct TagNumbersSection: View {
    @Binding var draft: TagDraft
    let trackProblem: String?
    let yearProblem: String?

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                TextField("Track number", text: $draft.track)
                    .keyboardType(.numberPad)
                    .accessibilityIdentifier("tag-track")
                if let trackProblem {
                    Text(trackProblem).font(.footnote).foregroundStyle(.red)
                        .accessibilityIdentifier("tag-track-error")
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                TextField("Year", text: $draft.year)
                    .keyboardType(.numberPad)
                    .accessibilityIdentifier("tag-year")
                if let yearProblem {
                    Text(yearProblem).font(.footnote).foregroundStyle(.red)
                        .accessibilityIdentifier("tag-year-error")
                }
            }
        } footer: {
            Text("Leave a field blank to clear it.")
        }
    }
}

private struct TagLookupSection: View {
    @EnvironmentObject var music: Music
    let onApply: ([String: Any]) -> Void
    @State private var lookup: String
    @State private var candidates: [[String: Any]] = []
    @State private var searching = false
    @State private var message = ""

    init(artist: String, title: String, onApply: @escaping ([String: Any]) -> Void) {
        self.onApply = onApply
        _lookup = State(initialValue: [artist, title].filter { !$0.isEmpty }.joined(separator: " "))
    }

    var body: some View {
        Section {
            HStack {
                TextField("Artist and title", text: $lookup)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit { Task { await find() } }
                if searching {
                    ProgressView()
                } else {
                    Button("Find") { Task { await find() } }
                        .disabled(lookup.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            if !message.isEmpty {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(CatalogRow.entries(candidates)) { entry in
                Button { onApply(entry.value) } label: { candidateRow(entry.value) }
                    .buttonStyle(.plain)
            }
        } header: {
            Text("Find metadata")
        } footer: {
            Text("Choose a match to fill the form, then review and save.")
        }
    }

    private func candidateRow(_ candidate: [String: Any]) -> some View {
        let item: [String: Any] = ["title": candidate["title"] ?? "", "artworkUrl": candidate["artwork"] ?? candidate["artworkUrl"] ?? ""]
        let details = [candidate["artist"] as? String, candidate["album"] as? String, (candidate["year"] as? NSNumber).map { "\($0.intValue)" }]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return HStack(spacing: 12) {
            ArtworkView(item: item, kind: .album, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(candidate["title"] as? String ?? "Untitled").lineLimit(1)
                Text(details).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if let source = candidate["source"] as? String, !source.isEmpty {
                Text(source.capitalized).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func find() async {
        let query = lookup.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let core = music.core, !query.isEmpty else { return }
        searching = true; message = ""
        defer { searching = false }
        do {
            let text = try await Task.detached { try core.metadataLookup(query: query) }.value
            let value = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) ?? [:]
            candidates = (value as? [[String: Any]]) ?? ((value as? [String: Any])?["candidates"] as? [[String: Any]] ?? [])
            if candidates.isEmpty { message = "No matches. Try a shorter search." }
        } catch {
            candidates = []
            message = "Metadata search is unavailable. Check the connection and retry."
        }
    }
}
