import Foundation

/// Byte requests can resume mid-range, probe across EOF, or ignore the stated
/// length and ask for the rest of the track. Never add untrusted lengths.
struct OpusReadRange: Equatable {
    let offset: UInt64
    let count: UInt32
    let finishesRequest: Bool

    init?(fileSize: UInt64, requested: Int64, current: Int64, length: Int, toEnd: Bool) {
        guard requested >= 0, current >= 0, toEnd || length >= 0 else { return nil }
        let start = UInt64(requested)
        let position = max(start, UInt64(current))
        let available = fileSize - min(fileSize, start)
        let total = toEnd ? available : min(available, UInt64(length))
        let remaining = total - min(total, position - start)
        offset = position
        count = UInt32(min(remaining, 64 * 1024))
        finishesRequest = remaining == count
    }
}

/// This marker describes the player's virtual stream. Both kinds of
/// download contain the same original Ogg Opus data.
enum OpusPlaybackFormat: String, CaseIterable {
    case wav, caf

    init(file: URL) {
        self = file.lastPathComponent.hasSuffix(".caf.zopus") ? .caf : .wav
    }

    var downloadSuffix: String { self == .caf ? "caf.zopus" : "zopus" }

    static func requiredChecks(for songs: [[String: Any]]) -> Set<Self> {
        var formats = Set<Self>()
        for song in songs where DownloadTransferPolicy.isOpusSong(song) {
            formats.insert(.wav)
            // The core uses the exact decoded byte count. Check both formats
            // ahead of time near the stereo RIFF limit or for unknown lengths.
            let duration = (song["duration"] as? NSNumber)?.doubleValue ?? 0
            if duration <= 0 || duration >= 3 * 3_600 { formats.insert(.caf) }
        }
        return formats
    }
}

/// Thirteen 20 ms Opus silence packets (F8 FF FE) with pre-skip and end trim
/// for exactly 12,000 stereo frames. Used to check the actual playback path
/// without starting audio or touching any song in the library.
enum OpusPlaybackProbe {
    static let sample = Data(base64Encoded:
        "T2dnUwACAAAAAAAAAAABAAAAAAAAAAJihVwBE09wdXNIZWFkAQI4AYC7AAAAAABPZ2dTAAAAAAAAAAAAAAEAAAABAAAA" +
        "h1hgGgEQT3B1c1RhZ3MAAAAAAAAAAE9nZ1MABBgwAAAAAAAAAQAAAAIAAAAh3s+CDQMDAwMDAwMDAwMDAwP4//74//74" +
        "//74//74//74//74//74//74//74//74//74//74//4=")!

    static func accepts(playable: Bool, duration: Double) -> Bool {
        playable && duration.isFinite && abs(duration - 0.25) < 0.01
    }
}
