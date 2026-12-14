import Foundation
import XCTest
@testable import ZayMusic

private final class LoadedArt: NSObject {}

final class ArtworkLoaderTests: XCTestCase {
    func testArtworkCacheKeySeparatesSizesAndIgnoresEmptyFields() {
        let item: [String: Any] = [
            "artworkUrl": "https://a/cover",
            "coverArt": "",
            "albumId": "album-1",
            "id": "song-1",
        ]
        XCTAssertEqual(artworkCacheKey(item, size: 120), "120|https://a/cover|album-1")
        XCTAssertEqual(artworkCacheKey(item, size: 600), "600|https://a/cover|album-1")
        XCTAssertNotEqual(artworkCacheKey(item, size: 120), artworkCacheKey(item, size: 600))
        XCTAssertNil(artworkCacheKey(["id": "song-1"], size: 120))
    }

    @MainActor
    func testConcurrentLoadsForOneKeyFetchAndDecodeOnce() async {
        let loader = ArtworkLoader<LoadedArt>()
        var cache: [String: LoadedArt] = [:]
        var cacheChecks = 0
        var fetchCount = 0
        var decodeCount = 0
        var fetchStarted: CheckedContinuation<Void, Never>?
        var resumeFetch: CheckedContinuation<Void, Never>?

        let cached: (String) -> LoadedArt? = { key in
            cacheChecks += 1
            return cache[key]
        }
        let fetch: () async -> LoadedArt? = {
            fetchCount += 1
            fetchStarted?.resume()
            fetchStarted = nil
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                resumeFetch = continuation
            }
            decodeCount += 1
            return LoadedArt()
        }
        let store: (String, LoadedArt) -> Void = { key, value in cache[key] = value }

        let first = Task {
            await loader.load(key: "120|cover", cached: cached, fetch: fetch, store: store)
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            fetchStarted = continuation
        }
        let second = Task {
            await loader.load(key: "120|cover", cached: cached, fetch: fetch, store: store)
        }
        await Task.yield()
        XCTAssertEqual(cacheChecks, 2, "the second caller must check the cache and join the pending load")
        XCTAssertEqual(loader.inFlightCount, 1)
        resumeFetch?.resume()
        resumeFetch = nil

        let firstImage = await first.value
        let secondImage = await second.value
        XCTAssertNotNil(firstImage)
        XCTAssertTrue(firstImage === secondImage)
        XCTAssertEqual(fetchCount, 1)
        XCTAssertEqual(decodeCount, 1)
        XCTAssertEqual(loader.inFlightCount, 0)
        XCTAssertTrue(cache["120|cover"] === firstImage)
    }

    @MainActor
    func testCachedHitNeedsNoFetchOrDecode() async {
        let loader = ArtworkLoader<LoadedArt>()
        let cachedImage = LoadedArt()
        var cache: [String: LoadedArt] = ["120|cover": cachedImage]
        var fetchCount = 0

        let result = await loader.load(key: "120|cover", cached: { cache[$0] }, fetch: {
            fetchCount += 1
            return LoadedArt()
        }, store: { key, value in
            cache[key] = value
        })
        XCTAssertTrue(result === cachedImage)
        XCTAssertEqual(fetchCount, 0)
    }

    @MainActor
    func testFailedLoadIsNotCachedAndNextCallRetries() async {
        let loader = ArtworkLoader<LoadedArt>()
        var cache: [String: LoadedArt] = [:]
        var fetchCount = 0
        let fetch: () async -> LoadedArt? = {
            fetchCount += 1
            return fetchCount == 1 ? nil : LoadedArt()
        }

        let first = await loader.load(key: "120|cover", cached: { cache[$0] }, fetch: fetch, store: { cache[$0] = $1 })
        XCTAssertNil(first)
        XCTAssertTrue(cache.isEmpty)
        XCTAssertEqual(loader.inFlightCount, 0)

        let second = await loader.load(key: "120|cover", cached: { cache[$0] }, fetch: fetch, store: { cache[$0] = $1 })
        XCTAssertNotNil(second)
        XCTAssertEqual(fetchCount, 2)
        XCTAssertNotNil(cache["120|cover"])
    }
}
