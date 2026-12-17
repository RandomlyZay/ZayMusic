import Foundation

/// The same song can occur several times, even back to back. Only the actual
/// player item identifies a play. Keep it alive until its handoff is consumed.
struct PlaybackSequence<Item: AnyObject> {
    struct Entry {
        let item: Item
        let songID: String
        var ended = false
    }

    private(set) var entries: [Entry] = []
    var active: Item? { entries.first?.item }

    func index(of item: Item) -> Int? {
        entries.firstIndex { $0.item === item }
    }

    mutating func append(_ item: Item, songID: String) {
        entries.append(Entry(item: item, songID: songID))
    }

    /// End notifications and current-item changes can arrive in either order.
    /// Remember an early end, but never pair the next title with this item's clock.
    mutating func ended(_ item: Item) {
        guard let index = index(of: item) else { return }
        entries[index].ended = true
    }

    /// A prepared successor proves the handoff even if the end notification
    /// is late. A nil current item alone may instead mean failure or teardown.
    func completedCount(before current: Item?) -> Int {
        if let current { return index(of: current) ?? 0 }
        // The player can also lose a preload entirely. In an empty player
        // only the prefix through a known end has actually been played.
        return entries.lastIndex(where: \.ended).map { $0 + 1 } ?? 0
    }

    mutating func consumeFirst() {
        entries.removeFirst()
    }

    mutating func discard(from index: Int) -> [Item] {
        let removed = entries[index...].map(\.item)
        entries.removeSubrange(index...)
        return removed
    }

    /// Queue edits and radio can change the plan while items are buffered.
    /// Preserve only the matching prefix in the correct order.
    func matchingUpcoming(_ songIDs: [String]) -> Int {
        zip(entries.dropFirst(), songIDs).prefix { $0.songID == $1 }.count
    }
}
