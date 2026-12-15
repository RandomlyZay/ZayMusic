import Foundation

/// The two choices in the artist Radio menu.
enum ArtistRadioAction: String {
    case artistRadio = "radio"
    case libraryShuffle

    init?(context: [String: Any]) {
        guard context["kind"] as? String == "artists",
              let value = context["artistMode"] as? String else { return nil }
        self.init(rawValue: value)
    }

    /// An explicit artist session overrides Autoplay only for this queue.
    static func canExtend(_ context: [String: Any], autoplay: Bool) -> Bool {
        guard let mode = Self(context: context) else { return autoplay }
        return mode == .artistRadio
    }

    func detail(artist: String) -> String {
        switch self {
        case .artistRadio: return "\(artist) and similar artists"
        case .libraryShuffle: return "Only your saved songs by \(artist)"
        }
    }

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
    let browse = artistNonemptyText(context["browseId"])
    guard let id = artistNonemptyText(context["id"]) ?? browse.map({ "ytartist:" + $0 }) else { return nil }
    guard let name = artistNonemptyText(context["name"]) ?? artistNonemptyText(context["title"])
        ?? artistNonemptyText(title) else { return nil }
    var normalized = context
    normalized["kind"] = "artists"
    normalized["id"] = id
    normalized["name"] = name
    return normalized
}

/// Never scan a large collection to prepare the first ten artist songs.
private func artistRadioSeeds(_ rows: [[String: Any]]) -> [[String: Any]] {
    Array(rows.lazy.filter { isSongRow($0) && artistNonemptyText($0["id"]) != nil }.prefix(10))
}

struct ArtistRadioRequest {
    let context: [String: Any]
    let selection: [String: Any]
    let failure: String
    let waitingForStation: Bool
}

/// Builds the play request without reading the catalog or encoding on the main actor.
func artistRadioRequest(_ action: ArtistRadioAction, context: [String: Any], title: String,
                        popular: [[String: Any]], fallback: [[String: Any]]) -> ArtistRadioRequest? {
    guard let normalized = artistRadioContext(context, title: title) else { return nil }
    let selection: [String: Any]
    let waiting: Bool
    switch action {
    case .artistRadio:
        let ranked = artistRadioSeeds(popular)
        let songs = ranked.isEmpty ? artistRadioSeeds(fallback) : ranked
        selection = ["op": "artistRadio", "songs": songs]
        waiting = songs.isEmpty
    case .libraryShuffle:
        selection = ["op": "artistLibraryShuffle"]
        waiting = false
    }
    return ArtistRadioRequest(context: normalized, selection: selection, failure: action.failureMessage,
                              waitingForStation: waiting)
}
