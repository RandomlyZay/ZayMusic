import Foundation

/// The head and tail of one remote media item, kept as pure in-memory buffers.
/// Bytes in the gap between them are unknown, so reads never invent them.
struct PlaybackRanges: Sendable {
    static let prefixSize = 96 * 1024

    let size: Int64
    private let prefix: Data
    private let suffix: Data

    init?(size: Int64, prefix: Data, suffix: Data) {
        guard size >= prefix.count, size - Int64(prefix.count) >= suffix.count else { return nil }
        self.size = size
        self.prefix = Data(prefix)
        self.suffix = Data(suffix)
    }

    /// Reads requested bytes from the cached ranges, truncating at EOF. Returns
    /// nil when any needed byte falls outside both ranges.
    func bytes(offset: Int64, count: Int) -> Data? {
        guard offset >= 0, count >= 0 else { return nil }
        guard offset < size else { return Data() }
        let available = size - offset
        let take = min(Int64(count), available)
        let end = offset + take
        let headCount = Int64(prefix.count)
        let tailStart = size - Int64(suffix.count)
        var next = offset
        var result = Data()
        if next < headCount {
            let stop = min(end, headCount)
            result.append(contentsOf: prefix[Int(next)..<Int(stop)])
            next = stop
        }
        if next < end {
            guard next >= tailStart else { return nil }
            let lower = Int(next - tailStart)
            let upper = Int(end - tailStart)
            result.append(contentsOf: suffix[lower..<upper])
        }
        return result
    }

    /// Parses an exact `bytes first-last/total` response for the request,
    /// accepting a shorter response only when it ends at the item's EOF.
    static func fileSize(contentRange: String?, offset: Int64, count: Int) -> Int64? {
        guard let contentRange, offset >= 0, count > 0 else { return nil }
        let fields = contentRange.components(separatedBy: " ")
        guard fields.count == 2, fields[0].lowercased() == "bytes" else { return nil }
        let parts = fields[1].components(separatedBy: "/")
        guard parts.count == 2 else { return nil }
        let bounds = parts[0].components(separatedBy: "-")
        guard bounds.count == 2,
              let first = parseDigits(bounds[0]), let last = parseDigits(bounds[1]),
              let total = parseDigits(parts[1]),
              first == offset, last >= first, last < total else { return nil }
        guard last - first + 1 == min(Int64(count), total - first) else { return nil }
        return total
    }

    /// Covers about 13 seconds at the item's average bitrate plus margin,
    /// bounded between 192 KiB and 1.5 MiB and capped so it never overlaps
    /// the prefix.
    static func suffixSize(fileSize: Int64, duration: Double) -> Int {
        let minimum = 192 * 1024
        let maximum = 1_536 * 1024
        guard fileSize > 0 else { return 0 }
        let available = fileSize - Int64(prefixSize)
        guard available > 0 else { return 0 }
        let estimate = duration.isFinite && duration > 0 ? Double(fileSize) / duration * 13 * 1.25 : 0
        let requested = Int64(min(max(estimate, Double(minimum)), Double(maximum)).rounded(.up))
        return Int(min(requested, available))
    }

    private static func parseDigits(_ text: String) -> Int64? {
        guard !text.isEmpty,
              text.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              let value = Int64(text) else { return nil }
        return value
    }
}
