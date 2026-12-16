import Foundation

struct PlayerHeaderText: Equatable {
    var caption: String? = nil
    var title: String
    var collectionKind: String? = nil
}

func queueSourceTitle(_ context: [String: Any]) -> String {
    guard let name = context["name"] as? String, !name.isEmpty else { return "Next up" }
    if context["kind"] as? String == "songRadio" { return "From \(name) Radio" }
    switch ArtistRadioAction(context: context) {
    case .artistRadio: return "From \(name) Radio"
    case .libraryShuffle: return "Your songs by \(name)"
    case nil: return "From \(name)"
    }
}

func playerHeaderText(context: [String: Any], viaRadio: Bool) -> PlayerHeaderText {
    if context["kind"] as? String == "songRadio" {
        guard let name = context["name"] as? String,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return PlayerHeaderText(title: "Now playing")
        }
        return PlayerHeaderText(caption: "PLAYING FROM SONG RADIO", title: name)
    }
    let mode = ArtistRadioAction(context: context)
    if viaRadio && mode == nil { return PlayerHeaderText(caption: "PLAYING FROM", title: "Autoplay") }
    guard let kind = context["kind"] as? String else { return PlayerHeaderText(title: "Now playing") }
    if kind == "liked" {
        return PlayerHeaderText(caption: "PLAYING FROM", title: "Liked Songs", collectionKind: kind)
    }
    if kind == "downloads" {
        return PlayerHeaderText(caption: "PLAYING FROM", title: "Downloads", collectionKind: kind)
    }
    let caption: String
    switch kind {
    case "playlists": caption = "PLAYING FROM LABEL"
    case "albums": caption = "PLAYING FROM ALBUM"
    case "artists":
        switch mode {
        case .artistRadio: caption = "PLAYING FROM ARTIST RADIO"
        case .libraryShuffle: caption = "PLAYING FROM YOUR LIBRARY"
        case nil: caption = "PLAYING FROM ARTIST"
        }
    default: return PlayerHeaderText(title: "Now playing")
    }
    guard let name = context["name"] as? String,
          !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        return PlayerHeaderText(title: "Now playing")
    }
    let id = context["id"] as? String ?? ""
    return PlayerHeaderText(caption: caption, title: name, collectionKind: id.isEmpty ? nil : kind)
}

/// The iPhone plays 4 dB hotter than the shared ReplayGain target. Unity stays the ceiling,
/// so a track already at its original level is never amplified.
let playerGainBoost = pow(10.0, 4.0 / 20.0)

/// `gain` is the core's combined value (song ReplayGain attenuated by the listener's volume)
/// and `volume` is that volume on its own. Capping at `volume` instead of at 1 keeps the
/// listener's setting intact when the 4 dB boost would otherwise pass unity.
func playerVolume(gain: Double, volume: Double) -> Float {
    let ceiling = volume.isFinite ? min(max(volume, 0), 1) : 1
    let bounded = gain.isFinite ? min(max(gain, 0), 1) : 1
    return Float(min(ceiling, bounded * playerGainBoost))
}

/// Channels are normalized, nonlinear sRGB values.
struct PlayerRGB: Equatable {
    let red: Double
    let green: Double
    let blue: Double

    static let white = Self(red: 1, green: 1, blue: 1)
    static let neutral = Self(red: 0.16, green: 0.16, blue: 0.16)

    var luminance: Double {
        func linear(_ channel: Double) -> Double {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    func contrast(with other: Self) -> Double {
        let first = luminance
        let second = other.luminance
        return (max(first, second) + 0.05) / (min(first, second) + 0.05)
    }

    /// Keep the artwork hue while ensuring the text has the requested contrast.
    func darkened(for foreground: Self = .white, contrast: Double = 4.5) -> Self {
        let limit = (foreground.luminance + 0.05) / contrast - 0.05
        guard luminance > limit else { return self }
        func scaled(_ factor: Double) -> Self {
            Self(red: red * factor, green: green * factor, blue: blue * factor)
        }
        var low = 0.0
        var high = 1.0
        for _ in 0..<16 {
            let middle = (low + high) / 2
            if scaled(middle).luminance <= limit { low = middle }
            else { high = middle }
        }
        return scaled(low)
    }
}

/// Select the most common color bucket, then average its pixels to retain the cover's hue.
func dominantPlayerColor(rgba: [UInt8]) -> PlayerRGB? {
    struct Bucket {
        var count = 0
        var red = 0
        var green = 0
        var blue = 0
    }
    var buckets = Array(repeating: Bucket(), count: 8 * 8 * 8)
    for offset in stride(from: 0, to: rgba.count - rgba.count % 4, by: 4) {
        guard rgba[offset + 3] == 255 else { continue }
        let red = Int(rgba[offset])
        let green = Int(rgba[offset + 1])
        let blue = Int(rgba[offset + 2])
        let index = (red >> 5) * 64 + (green >> 5) * 8 + (blue >> 5)
        buckets[index].count += 1
        buckets[index].red += red
        buckets[index].green += green
        buckets[index].blue += blue
    }
    guard let bucket = buckets.max(by: { $0.count < $1.count }), bucket.count > 0 else { return nil }
    let divisor = Double(bucket.count) * 255
    return PlayerRGB(red: Double(bucket.red) / divisor, green: Double(bucket.green) / divisor, blue: Double(bucket.blue) / divisor)
}

/// The previous phone build used M4A for these sources. Native M4A files stay unchanged.
func needsPhoneMP4(_ song: [String: Any]) -> Bool {
    guard let suffix = song["suffix"] as? String else { return false }
    return DownloadTransferPolicy.isOpusSong(song) || ["ogg", "oga", "webm"].contains(suffix)
}

func phoneAudioURL(_ url: URL, supportsOpus: Bool) -> URL {
    guard !supportsOpus, !url.isFileURL, url.lastPathComponent == "original.mp4",
          url.path.contains("/api/fetch/audio/") else { return url }
    return url.appending(queryItems: [URLQueryItem(name: "alac", value: "true")])
}
