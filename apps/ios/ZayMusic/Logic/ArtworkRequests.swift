import Foundation

/// The core's artwork identity plus the requested pixel size, so each size is cached
/// and fetched separately without sharing across unrelated source fields.
func artworkCacheKey(_ item: [String: Any], size: Int) -> String? {
    let source = [item["artworkUrl"], item["coverArt"], item["albumId"]]
        .compactMap { $0 as? String }
        .filter { !$0.isEmpty }
    guard !source.isEmpty else { return nil }
    return "\(size)|\(source.joined(separator: "|"))"
}

/// Shares one in-flight fetch/decode between every caller asking for the same artwork key.
@MainActor
final class ArtworkLoader<Value: AnyObject> {
    private var inFlight: [String: Task<Value?, Never>] = [:]

    var inFlightCount: Int { inFlight.count }

    func load(
        key: String,
        cached: (String) -> Value?,
        fetch: @escaping () async -> Value?,
        store: @escaping (String, Value) -> Void
    ) async -> Value? {
        if let hit = cached(key) { return hit }
        if let running = inFlight[key] { return await running.value }
        let task = Task<Value?, Never> {
            let value = await fetch()
            if let value { store(key, value) }
            inFlight[key] = nil
            return value
        }
        inFlight[key] = task
        return await task.value
    }
}
