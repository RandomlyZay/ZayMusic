import SwiftUI
import AVKit
import UIKit

/// Visual tokens. Green is reserved for play, now-playing and "on" states.
enum Theme {
    static let accent = Color(red: 0.118, green: 0.843, blue: 0.376)
    static let elevated = Color(white: 0.16)
    /// Muted gradient pairs for placeholder art; the Linux client uses the same hues.
    static let placeholders: [(Color, Color)] = [
        (Color(red: 0.29, green: 0.23, blue: 0.56), Color(red: 0.12, green: 0.11, blue: 0.23)),
        (Color(red: 0.56, green: 0.23, blue: 0.36), Color(red: 0.18, green: 0.08, blue: 0.14)),
        (Color(red: 0.18, green: 0.44, blue: 0.56), Color(red: 0.06, green: 0.15, blue: 0.20)),
        (Color(red: 0.56, green: 0.42, blue: 0.18), Color(red: 0.20, green: 0.14, blue: 0.06)),
        (Color(red: 0.18, green: 0.56, blue: 0.39), Color(red: 0.06, green: 0.20, blue: 0.13)),
        (Color(red: 0.44, green: 0.18, blue: 0.56), Color(red: 0.15, green: 0.06, blue: 0.20)),
        (Color(red: 0.56, green: 0.25, blue: 0.18), Color(red: 0.20, green: 0.08, blue: 0.06)),
        (Color(red: 0.25, green: 0.31, blue: 0.44), Color(red: 0.08, green: 0.11, blue: 0.15)),
    ]
    static func placeholder(for name: String) -> (Color, Color) {
        let hash = name.utf8.reduce(UInt32(7)) { $0 &* 31 &+ UInt32($1) }
        return placeholders[Int(hash % UInt32(placeholders.count))]
    }
}

enum ArtKind {
    case song, album, artist, playlist, genre, liked, other
    init(catalogKind: String) {
        switch catalogKind {
        case "songs": self = .song
        case "albums", "newAlbums": self = .album
        case "artists": self = .artist
        case "playlists": self = .playlist
        case "genres": self = .genre
        case "liked": self = .liked
        default: self = .other
        }
    }
    var symbol: String {
        switch self {
        case .song: return "music.note"
        case .album: return "opticaldisc"
        case .artist: return "person.fill"
        case .playlist: return "music.note.list"
        case .genre: return "guitars"
        case .liked: return "heart.fill"
        case .other: return "square.stack"
        }
    }
}

/// Cover art from the shared core's gateway cache, over a deliberate gradient placeholder.
struct ArtworkView: View {
    @EnvironmentObject var music: Music
    let item: [String: Any]
    var kind: ArtKind = .song
    var size: CGFloat = 48
    var symbol: String? = nil
    @State private var image: UIImage?
    @State private var imageKey: String?

    private var sourceKey: String {
        [item["artworkUrl"], item["coverArt"], item["albumId"], item["id"]].compactMap { $0 as? String }.joined(separator: "|")
    }
    private var key: String { sourceKey.isEmpty ? "" : "\(pixels)|\(sourceKey)" }
    private var pixels: Int { size <= 56 ? 120 : size <= 120 ? 240 : 600 }
    private var displayImage: UIImage? {
        guard kind != .liked, !key.isEmpty else { return nil }
        if imageKey == key, let image { return image }
        return music.cachedArtwork(item, size: pixels)
    }

    var body: some View {
        let colors = kind == .liked
            ? (Color(red: 0.27, green: 0.04, blue: 0.96), Color(red: 0.77, green: 0.94, blue: 0.85))
            : Theme.placeholder(for: rowTitle(item))
        ZStack {
            LinearGradient(colors: [colors.0, colors.1], startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: symbol ?? kind.symbol)
                .font(.system(size: size * 0.38, weight: .semibold))
                .foregroundStyle(.white.opacity(kind == .liked ? 1 : 0.75))
            if let image = displayImage {
                Image(uiImage: image).resizable().scaledToFill()
            }
        }
        .frame(width: size, height: size)
        .clipShape(kind == .artist ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: size >= 120 ? 8 : 4, style: .continuous)))
        .accessibilityHidden(true)
        .task(id: key) {
            guard kind != .liked, !key.isEmpty else {
                image = nil
                imageKey = nil
                return
            }
            if let cached = music.cachedArtwork(item, size: pixels) {
                image = cached
                imageKey = key
                return
            }
            let requestedCore = music.core
            image = nil
            imageKey = key
            let loaded = await music.artwork(item, size: pixels)
            guard !Task.isCancelled, music.core === requestedCore else { return }
            image = loaded
            imageKey = key
        }
    }
}
