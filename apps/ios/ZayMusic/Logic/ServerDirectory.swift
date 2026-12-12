import Foundation

/// The origin that owned the app's single data directory before servers could be switched.
/// It keeps that directory forever, so its downloads and listening history survive a round trip.
let serverLegacyOwnerKey = "serverLegacyOwner"

/// Scheme, lowercase host, non-default port and path. Credentials, queries and fragments are
/// already rejected by `validatedServerAddress`, and a bare "/" path is no path at all.
private func serverParts(_ address: String) -> (origin: String, path: String)? {
    guard let valid = validatedServerAddress(address), let parts = URLComponents(string: valid),
          let scheme = parts.scheme?.lowercased(), let host = parts.host?.lowercased(), !host.isEmpty else { return nil }
    let port = parts.port.flatMap { ($0 == 443 && scheme == "https") || ($0 == 80 && scheme == "http") ? nil : $0 }
    let path = parts.path.split(separator: "/").joined(separator: "/")
    return ("\(scheme)://\(host)\(port.map { ":\($0)" } ?? "")", path)
}

/// How the app tells two servers apart when connecting. The core builds every request from the
/// scheme, host and port alone, so a path-only difference is the same server.
func serverOriginKey(_ address: String) -> String? {
    serverParts(address)?.origin
}

/// How two servers' data is told apart: the origin plus any path prefix. Two servers never share
/// cached pages, a queue or downloaded files, so their song ids can never mix.
func serverDirectoryKey(_ address: String) -> String? {
    guard let parts = serverParts(address) else { return nil }
    return parts.path.isEmpty ? parts.origin : "\(parts.origin)/\(parts.path)"
}

/// FNV-1a: stable across launches and platforms, unlike Swift's per-process seeded hasher.
func serverDirectoryHash(_ text: String) -> String {
    var value: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in text.utf8 {
        value ^= UInt64(byte)
        value = value &* 0x100_0000_01b3
    }
    return String(format: "%016llx", value)
}

/// A readable, filesystem-safe and stable directory name for one server's data.
func serverDirectorySlug(_ address: String) -> String {
    let key = (serverDirectoryKey(address) ?? address.trimmingCharacters(in: .whitespacesAndNewlines)).lowercased()
    var name = ""
    var separated = true
    for scalar in key.unicodeScalars {
        if scalar.isASCII && CharacterSet.alphanumerics.contains(scalar) {
            name.unicodeScalars.append(scalar)
            separated = false
        } else if !separated {
            name.append("-")
            separated = true
        }
    }
    while name.hasSuffix("-") { name.removeLast() }
    if name.count > 48 {
        name = String(name.prefix(48))
        while name.hasSuffix("-") { name.removeLast() }
    }
    return "\(name)-\(serverDirectoryHash(key))"
}

/// Where one server keeps its catalog cache, queue and downloads. The legacy owner keeps the
/// app's existing directory, so switching away and back never moves its data.
func serverDataDirectory(root: URL, server: String, legacyOwner: String?) -> URL {
    guard let legacyOwner, let key = serverDirectoryKey(server), let legacy = serverDirectoryKey(legacyOwner),
          key != legacy else { return root }
    return root.appendingPathComponent("servers", isDirectory: true)
        .appendingPathComponent(serverDirectorySlug(server), isDirectory: true)
}

/// The pinned legacy owner, recorded the first time it is needed. Later switches leave it alone:
/// the server that is configured today keeps the one directory that already holds data.
func serverLegacyOwner(_ defaults: UserDefaults = .standard) -> String {
    if let owner = defaults.string(forKey: serverLegacyOwnerKey), validatedServerAddress(owner) != nil { return owner }
    let owner = defaults.string(forKey: "server").flatMap(validatedServerAddress) ?? previousServerAddress
    defaults.set(owner, forKey: serverLegacyOwnerKey)
    return owner
}

/// The production service carries forward the old development library IDs. Keep its
/// exact catalog and audio directory in place, even if another server owned the root.
func productionDataDirectory(root: URL, legacyOwner: String) -> URL {
    guard serverDirectoryKey(legacyOwner) != serverDirectoryKey(defaultServerAddress) else { return root }
    let previous = serverDataDirectory(root: root, server: previousServerAddress, legacyOwner: legacyOwner)
    if previous == root || FileManager.default.fileExists(atPath: previous.appendingPathComponent("catalog.sqlite").path) {
        return previous
    }
    return serverDataDirectory(root: root, server: defaultServerAddress, legacyOwner: legacyOwner)
}
