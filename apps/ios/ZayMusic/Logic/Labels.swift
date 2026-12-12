import Foundation

/// Keep Navidrome's playlist IDs and order. A recording appearing twice in
/// one label counts once, even when it appears at several positions.
enum LabelMatch: String, CaseIterable {
    case all = "Match all"
    case any = "Match any"

    func songs(in groups: [[[String: Any]]]) -> [[String: Any]] {
        guard !groups.isEmpty else { return [] }
        var tracks: [[String: Any]] = []
        var counts: [String: Int] = [:]
        for group in groups {
            var inLabel = Set<String>()
            for var row in group {
                guard isLibrarySong(row), let id = row["id"] as? String,
                      inLabel.insert(id).inserted else { continue }
                if counts[id] == nil {
                    // A mix has no single label position or removal target.
                    row.removeValue(forKey: "playlistIndex")
                    row.removeValue(forKey: "playlistId")
                    tracks.append(row)
                }
                counts[id, default: 0] += 1
            }
        }
        if self == .any { return tracks }
        return tracks.filter { counts[$0["id"] as? String ?? ""] == groups.count }
    }
}

/// Edits are local until Done. A second tap always restores the original
/// selection, including a partially labelled multi-song selection.
struct LabelDraft {
    typealias Edit = PlaylistMembership.Edit
    typealias Mark = PlaylistMembership.Mark
    private(set) var changes: [String: Edit] = [:]
    private(set) var newNames: [String: String] = [:]

    var isEmpty: Bool { changes.isEmpty }

    func mark(for id: String, original: Mark) -> Mark {
        switch changes[id] {
        case .add: return .all
        case .remove: return .none
        case nil: return original
        }
    }

    mutating func toggle(_ id: String, original: Mark) {
        if changes.removeValue(forKey: id) == nil {
            changes[id] = original == .all ? .remove : .add
        }
    }

    mutating func create(_ name: String) -> String {
        let key = UUID().uuidString
        newNames[key] = name
        changes[key] = .add
        return key
    }

    mutating func materialize(_ temporary: String, as id: String) {
        newNames.removeValue(forKey: temporary)
        changes[id] = changes.removeValue(forKey: temporary)
    }

    mutating func committed(_ id: String) {
        changes.removeValue(forKey: id)
    }

    /// Moving a song must never remove its last home before its new home
    /// has been accepted. Local-only names are materialized at save time.
    func orderedIDs(_ order: [String]) -> [String] {
        order.filter { changes[$0] == .add } + order.filter { changes[$0] == .remove }
    }
}
