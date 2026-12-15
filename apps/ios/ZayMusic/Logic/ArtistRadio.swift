import Foundation

/// The two choices in the artist Radio menu.
enum ArtistRadioAction: Equatable {
    case artistRadio
    case libraryShuffle

    var title: String {
        switch self {
        case .artistRadio: return "Artist Radio"
        case .libraryShuffle: return "Shuffle My Library"
        }
    }

    var systemImage: String {
        switch self {
        case .artistRadio: return "dot.radiowaves.left.and.right"
        case .libraryShuffle: return "shuffle"
        }
    }

    var failureMessage: String {
        switch self {
        case .artistRadio: return "Couldn’t start artist radio."
        case .libraryShuffle: return "Couldn’t shuffle your library."
        }
    }

    func accessibilityLabel(artist: String) -> String {
        "\(title) for \(artist)"
    }
}

private func artistNonemptyText(_ value: Any?) -> String? {
    guard let text = value as? String else { return nil }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

/// Artist actions always carry a `kind: artists` context with a real id and name.
func artistRadioContext(_ context: [String: Any], title: String) -> [String: Any]? {
    guard let id = artistNonemptyText(context["id"]) ?? artistNonemptyText(context["browseId"]) else { return nil }
    let name = artistNonemptyText(context["name"]) ?? artistNonemptyText(context["title"])
        ?? artistNonemptyText(title) ?? "Artist"
    var normalized = context
    normalized["kind"] = "artists"
    normalized["id"] = id
    normalized["name"] = name
    return normalized
}

/// Radio needs a playable seed; library shuffle only needs a valid artist context
/// because the core queries saved credits itself.
struct ArtistRadioControls {
    let context: [String: Any]?
    let seedSongs: [[String: Any]]

    init(context: [String: Any], title: String, popular: [[String: Any]], fallback: [[String: Any]]) {
        let normalized = artistRadioContext(context, title: title)
        self.context = normalized
        let rows = playableRows(popular)
        let pool = rows.isEmpty ? playableRows(fallback) : rows
        seedSongs = normalized == nil ? [] : Array(pool.prefix(10))
    }

    var canShuffleLibrary: Bool { context != nil }
    var canStartRadio: Bool { context != nil && !seedSongs.isEmpty }
}

struct ArtistRadioRequest {
    let action: ArtistRadioAction
    let context: [String: Any]
    let selection: [String: Any]
    let failure: String
}

/// Builds the play request without reading the catalog or encoding on the main actor.
func artistRadioRequest(_ action: ArtistRadioAction, context: [String: Any], title: String,
                        popular: [[String: Any]], fallback: [[String: Any]]) -> ArtistRadioRequest? {
    let controls = ArtistRadioControls(context: context, title: title, popular: popular, fallback: fallback)
    guard let normalized = controls.context else { return nil }
    let selection: [String: Any]
    switch action {
    case .artistRadio:
        guard !controls.seedSongs.isEmpty else { return nil }
        selection = ["op": "artistRadio", "songs": controls.seedSongs]
    case .libraryShuffle:
        selection = ["op": "artistLibraryShuffle"]
    }
    return ArtistRadioRequest(action: action, context: normalized, selection: selection,
                              failure: action.failureMessage)
}
