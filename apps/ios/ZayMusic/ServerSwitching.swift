import Foundation

func nativeServerDirectory(for server: String, defaults: UserDefaults = .standard) -> URL {
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    let root = support.appendingPathComponent("ZayMusic")
    if nativeFixtureMode() { return root.appendingPathComponent("fixtures").appendingPathComponent(serverDirectorySlug(server)) }
    return productionDataDirectory(root: root, legacyOwner: serverLegacyOwner(defaults))
}

extension Music {
    /// One reachability probe and one status read for the Settings connection row. Loading on
    /// appear and on pull to refresh is enough: nothing here is polled.
    func refreshServerStatus() async {
        guard let core else {
            serverStatus = connectionStatus(reachable: false, youtube: [:])
            return
        }
        let reachable = await Task.detached(priority: .utility) {
            (try? core.api(service: "rest", endpoint: "ping", method: "GET", parameters: "{}")) != nil
        }.value
        var youtube: [String: Any] = [:]
        if reachable, let text = await Task.detached(operation: { try? core.managementStatus() }).value {
            youtube = decodeJSON(text)["youtube"] as? [String: Any] ?? [:]
        }
        serverStatus = connectionStatus(reachable: reachable, youtube: youtube)
    }
}
