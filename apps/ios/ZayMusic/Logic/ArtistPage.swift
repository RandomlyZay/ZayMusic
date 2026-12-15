import Foundation

/// An online artist starts with a saved page or the matching search results.
/// The overview is independently usable while the remaining releases load.
enum ArtistPageStage {
    case cached, overview, expanded

    static func needsPopular(_ page: [String: Any]) -> Bool {
        page["popularPending"] as? Bool == true && page["hasMore"] as? Bool == false
            && page["offline"] as? Bool != true
    }

    func collection(_ response: [String: Any], librarySongs: () -> [[String: Any]]) -> [String: Any] {
        guard !response.isEmpty else { return [:] }
        let context = response["context"] as? [String: Any] ?? [:]
        let remote = context["remote"] as? Bool == true
        let popular = playableRows(response["topSongs"] as? [[String: Any]] ?? [])
        let partial = response["preview"] as? Bool == true || (remote && response["hasMore"] as? Bool == true)
        let offline = response["offline"] as? Bool == true
        let pending = partial && (self == .cached || (self == .overview && remote && !offline))
        var page = response
        let syncedTracks = page.removeValue(forKey: "previewSongs") as? [[String: Any]]
        page["rows"] = popular
        page["extra"] = [
            "artistAlbums": artistReleaseRows(response["albums"] as? [[String: Any]] ?? []),
            "artistSingles": artistReleaseRows(response["singles"] as? [[String: Any]] ?? []),
            // The remote queue is the artist's ranked songs. A library artist
            // has a distinct, complete track list for Play and Shuffle.
            "artistSongs": remote ? popular : (syncedTracks ?? librarySongs()),
            "artistReleasesPending": pending,
            "artistReleasesFailed": partial && !pending,
        ] as [String: Any]
        return page
    }
}
