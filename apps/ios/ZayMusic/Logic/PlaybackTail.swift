import Foundation

/// An optional, shorter playback boundary. Only a complete decode through EOF
/// can establish silence. Never estimate it from a catalog duration or a pause
/// in the middle of the track.
struct PlaybackTail {
    static let window = 10.0
    private static let quiet: Float = 0.00031623 // -70 dBFS peak, in every channel
    private static let minimumSilence = 0.8
    private static let release = 0.20

    let startFrame: Int64
    let totalFrames: Int64
    let rate: Double
    let channels: Int
    private var cursor: Int64
    private var lastSound: Int64?

    init?(totalFrames: Int64, rate: Double, channels: Int) {
        guard (8_000...192_000).contains(rate), (1...2).contains(channels),
              totalFrames > 0 else { return nil }
        self.totalFrames = totalFrames
        self.rate = rate
        self.channels = channels
        startFrame = max(0, totalFrames - Int64(rate * Self.window))
        cursor = startFrame
    }

    var remaining: Int64 { totalFrames - cursor }

    /// Interleaved, unscaled float samples, starting at startFrame.
    mutating func append(_ samples: UnsafeBufferPointer<Float>) -> Bool {
        let frames = samples.count / channels
        guard frames > 0, samples.count % channels == 0, frames <= remaining,
              samples.allSatisfy(\.isFinite) else { return false }
        if let index = samples.lastIndex(where: { abs($0) > Self.quiet }) {
            lastSound = cursor + Int64(index / channels) + 1
        }
        cursor += Int64(frames)
        return true
    }

    /// Leave a little room for the end of a fade. An entirely silent probe
    /// cannot establish a music-to-silence transition, so leave it untouched.
    func endTime(itemDuration: Double) -> Double? {
        guard remaining == 0, let lastSound,
              abs(itemDuration - Double(totalFrames) / rate) < 0.15,
              Double(totalFrames - lastSound) / rate >= Self.minimumSilence else { return nil }
        return Double(lastSound) / rate + Self.release
    }
}

func playbackDuration(item: Double, end: Double, catalog: Double) -> Double {
    let fallback = catalog.isFinite && catalog > 0 ? catalog : 0
    guard item.isFinite && item > 0 else { return fallback }
    return end.isFinite && end > 0 ? min(item, end) : item
}
