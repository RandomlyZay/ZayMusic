import Foundation

/// A station or a saved-only shuffle overrides Autoplay for just this queue.
enum PlaybackMode: Equatable {
    case standard, songRadio, artistRadio, libraryShuffle

    init(_ context: [String: Any]) {
        switch ArtistRadioAction(context: context) {
        case .artistRadio: self = .artistRadio
        case .libraryShuffle: self = .libraryShuffle
        case nil: self = context["kind"] as? String == "songRadio" ? .songRadio : .standard
        }
    }

    var isStation: Bool { self == .songRadio || self == .artistRadio }
    func canExtend(autoplay: Bool) -> Bool { self == .standard ? autoplay : isStation }
}

/// The two lanes the core's queue page names.
enum QueueLane: String, Equatable {
    case priority
    case main
}

/// One queued song as the queue sheet shows it.
///
/// `position` is the row's place in its lane's on-screen order, which the core's `restore`
/// and `moveItem` take as the destination. `queueIndex` is the core's own index for the row,
/// which `moveItem` takes as the source.
struct QueueEntry: Equatable {
    /// Index in the queue page's rows, so the view can render the song itself.
    let row: Int
    let lane: QueueLane
    let position: Int
    let queueIndex: Int
    let autoplay: Bool
    let songID: String
    /// How many earlier rows in the same lane share the song's id. Playlists can repeat a song.
    let occurrence: Int

    /// Stable while rows reorder, unique for repeated songs.
    var identity: String { "song-\(lane.rawValue)-\(songID)-\(occurrence)" }
}

/// The queue split into the sheet's sections, both lanes in playback order.
struct QueueLayout: Equatable {
    let showsAutoplay: Bool
    let priority: [QueueEntry]
    /// Everything after "Next in queue": the context's songs, then radio songs.
    let main: [QueueEntry]
    /// Where the first radio song sits in `main`. Radio songs are appended, so the Autoplay
    /// section is the tail of the lane; a radio song dragged above a queued one starts it earlier.
    let autoplayStart: Int

    /// Rows are the queue page's rows: the priority lane first, then the upcoming lane.
    init(rows: [[String: Any]], showsAutoplay: Bool = true) {
        self.showsAutoplay = showsAutoplay
        var priority: [QueueEntry] = []
        var main: [QueueEntry] = []
        var counts: [String: Int] = [:]
        for (index, row) in rows.enumerated() {
            guard let lane = (row["queueLane"] as? String).flatMap(QueueLane.init(rawValue:)),
                  let queueIndex = row["queueIndex"] as? Int else { continue }
            let songID = row["id"] as? String ?? ""
            let key = "\(lane.rawValue)|\(songID)"
            let occurrence = counts[key, default: 0]
            counts[key] = occurrence + 1
            let entry = QueueEntry(row: index, lane: lane,
                                   position: lane == .priority ? priority.count : main.count,
                                   queueIndex: queueIndex,
                                   autoplay: row["autoplay"] as? Bool ?? false,
                                   songID: songID, occurrence: occurrence)
            switch lane {
            case .priority: priority.append(entry)
            case .main: main.append(entry)
            }
        }
        self.priority = priority
        self.main = main
        self.autoplayStart = main.firstIndex { $0.autoplay } ?? main.count
    }

    var nextUp: ArraySlice<QueueEntry> { main[..<autoplayStart] }
    var autoplay: ArraySlice<QueueEntry> { main[autoplayStart...] }
}

/// One row of the sheet's single flat list. Headers are real rows so a drag can cross
/// sections; they are not draggable themselves.
enum QueueSheetItem: Equatable, Identifiable {
    enum Heading: String, Equatable {
        case nowPlaying, nextInQueue, nextFrom
    }

    case heading(Heading)
    case nowPlaying
    case song(QueueEntry)
    case autoplayToggle
    case autoplayFooter
    case empty

    var id: String {
        switch self {
        case .heading(let heading): return "heading-\(heading.rawValue)"
        case .nowPlaying: return "now-playing"
        case .song(let entry): return entry.identity
        case .autoplayToggle: return "autoplay-toggle"
        case .autoplayFooter: return "autoplay-footer"
        case .empty: return "empty"
        }
    }

    var entry: QueueEntry? {
        if case .song(let entry) = self { return entry }
        return nil
    }
}

/// A queue reorder that the core accepts across lanes.
struct QueueMove: Equatable {
    let fromLane: QueueLane
    /// The source row's `queueIndex`.
    let from: Int
    let toLane: QueueLane
    /// The destination's zero-based displayed position after the moved row is taken out.
    let to: Int

    var command: [String: Any] {
        ["op": "moveItem", "fromLane": fromLane.rawValue, "from": from,
         "toLane": toLane.rawValue, "to": to]
    }
}

extension QueueLayout {
    /// The flat list: headings, songs, then the Autoplay toggle and its footer.
    var items: [QueueSheetItem] {
        var items: [QueueSheetItem] = [.heading(.nowPlaying), .nowPlaying]
        // Hidden while empty; a song dropped above "Next from" still starts it.
        if !priority.isEmpty { items.append(.heading(.nextInQueue)) }
        items.append(contentsOf: priority.map(QueueSheetItem.song))
        items.append(.heading(.nextFrom))
        if priority.isEmpty && main.isEmpty { items.append(.empty) }
        items.append(contentsOf: nextUp.map(QueueSheetItem.song))
        if showsAutoplay { items.append(.autoplayToggle) }
        items.append(contentsOf: autoplay.map(QueueSheetItem.song))
        if showsAutoplay { items.append(.autoplayFooter) }
        return items
    }

    /// The command for a List move, or nil when nothing would change.
    ///
    /// A List move's `to` is the drop index before the moved row is taken out; the core wants
    /// the position after it is gone, which is one lower when the drop is below the source.
    /// Everything up to and including the "Next from" heading lands in "Next in queue", so a
    /// drop just above that heading ends the priority lane and one below it starts the main lane.
    func move(from: Int, to: Int) -> QueueMove? {
        let items = self.items
        guard items.indices.contains(from), case .song(let entry) = items[from] else { return nil }
        var remaining = items
        remaining.remove(at: from)
        let destination = min(max(to > from ? to - 1 : to, 0), remaining.count)
        let boundary = remaining.firstIndex(of: .heading(.nextFrom)) ?? remaining.count
        let toLane: QueueLane = destination <= boundary ? .priority : .main
        let position = remaining[..<destination].filter { $0.entry?.lane == toLane }.count
        guard toLane != entry.lane || position != entry.position else { return nil }
        return QueueMove(fromLane: entry.lane, from: entry.queueIndex, toLane: toLane, to: position)
    }
}
