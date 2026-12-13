import Foundation

func nativeServerDirectory(for server: String, defaults: UserDefaults = .standard) -> URL {
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    let root = support.appendingPathComponent("ZayMusic")
    if nativeFixtureMode() { return root.appendingPathComponent("fixtures").appendingPathComponent(serverDirectorySlug(server)) }
    return productionDataDirectory(root: root, legacyOwner: serverLegacyOwner(defaults))
}
