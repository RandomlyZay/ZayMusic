import ImageIO
import SwiftUI
import UIKit

struct PlayerBackground: View {
    @EnvironmentObject private var music: Music
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tint = PlayerRGB.neutral

    private static let cache: NSCache<NSString, ArtworkTint> = {
        let cache = NSCache<NSString, ArtworkTint>()
        cache.countLimit = 96
        return cache
    }()

    var body: some View {
        let core = music.core
        let song = music.currentSong
        let artwork = ["artworkUrl", "coverArt", "albumId"].map { song[$0] as? String ?? "" }
        let key: String? = core.flatMap { core in
            artwork.allSatisfy(\.isEmpty) ? nil : "\(ObjectIdentifier(core))|\(artwork.joined(separator: "|"))"
        }
        PlayerGradient(tint: tint)
            .ignoresSafeArea()
            .task(id: key) {
                guard let core, let key else { updateTint(.neutral); return }
                if let cached = Self.cache.object(forKey: key as NSString) {
                    updateTint(cached.color)
                    return
                }
                let foreground = accentRGB
                let color = await Task.detached(priority: .utility) {
                    let json = encodeJSON(song)
                    return ArtworkTint.sample(core: core, json: json)?.darkened(for: foreground)
                }.value
                guard !Task.isCancelled, music.core === core else { return }
                if let color {
                    Self.cache.setObject(ArtworkTint(color), forKey: key as NSString)
                }
                updateTint(color ?? .neutral)
            }
    }

    // Keep the green links above 4.5:1 too. White labels have a larger margin.
    private var accentRGB: PlayerRGB {
        var red: CGFloat = 1
        var green: CGFloat = 1
        var blue: CGFloat = 1
        UIColor(Theme.accent).getRed(&red, green: &green, blue: &blue, alpha: nil)
        return PlayerRGB(red: red, green: green, blue: blue)
    }

    private func updateTint(_ color: PlayerRGB) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.35)) {
            tint = color
        }
    }
}

private struct PlayerGradient: View, Animatable {
    var tint: PlayerRGB

    var animatableData: AnimatablePair<Double, AnimatablePair<Double, Double>> {
        get { AnimatablePair(tint.red, AnimatablePair(tint.green, tint.blue)) }
        set { tint = PlayerRGB(red: newValue.first, green: newValue.second.first, blue: newValue.second.second) }
    }

    var body: some View {
        LinearGradient(colors: [Color(red: tint.red, green: tint.green, blue: tint.blue), .black],
                       startPoint: .top, endPoint: .bottom)
    }
}

private final class ArtworkTint {
    let color: PlayerRGB

    init(_ color: PlayerRGB) { self.color = color }

    static func sample(core: NativeCore, json: String) -> PlayerRGB? {
        let cached = [120, 600, 240].lazy.compactMap { size in
            (try? core.artworkCacheUrl(itemJson: json, size: UInt32(size))).flatMap(URL.init(string:))
        }.first
        let source: CGImageSource?
        if let cached, let file = CGImageSourceCreateWithURL(cached as CFURL, nil) {
            source = file
        } else if let data = try? core.artwork(itemJson: json, size: 120) {
            source = CGImageSourceCreateWithData(data as CFData, nil)
        } else {
            return nil
        }
        let size = 32
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: size,
        ]
        guard let source, let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        return pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: size, height: size, bitsPerComponent: 8,
                                          bytesPerRow: size * 4, space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { return nil }
            context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
            return dominantPlayerColor(rgba: Array(bytes))
        }
    }
}
