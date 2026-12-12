import Foundation

let defaultServerAddress = "https://fedora-server.tailfc5dc.ts.net:8445"
let previousServerAddress = "https://devbox.tailfc5dc.ts.net:8445"

/// A server address that is safe to persist: HTTP(S) with a host and no credentials,
/// query or fragment. Mirrors the shared core's `set_preference` validation.
func validatedServerAddress(_ text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let parts = URLComponents(string: trimmed), let scheme = parts.scheme?.lowercased(),
          ["http", "https"].contains(scheme), let host = parts.host, !host.isEmpty,
          parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else { return nil }
    return trimmed
}

/// A saved development preference is never allowed to retarget the production app.
/// Remember only which server owned the original catalog before clearing the override.
func configuredServer(_ defaults: UserDefaults = .standard) -> String {
    _ = serverLegacyOwner(defaults)
    defaults.removeObject(forKey: "server")
    return defaultServerAddress
}

/// Only a gateway-advertised browser on the production host may handle sign-in.
func managedBrowserURL(_ config: [String: Any]) -> URL? {
    guard let text = config["remoteBrowserUrl"] as? String,
          let valid = validatedServerAddress(text),
          let url = URL(string: valid),
          url.scheme?.lowercased() == "https",
          url.host?.lowercased() == URL(string: defaultServerAddress)?.host,
          url.port == 8446 else { return nil }
    return url
}
