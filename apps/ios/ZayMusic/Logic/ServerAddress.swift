import Foundation

let defaultServerAddress = "https://devbox.tailfc5dc.ts.net:8445"

/// A server address that is safe to persist: HTTP(S) with a host and no credentials,
/// query or fragment. Mirrors the shared core's `set_preference` validation.
func validatedServerAddress(_ text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let parts = URLComponents(string: trimmed), let scheme = parts.scheme?.lowercased(),
          ["http", "https"].contains(scheme), let host = parts.host, !host.isEmpty,
          parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else { return nil }
    return trimmed
}

/// Older builds could store any text. Never keep an address carrying credentials.
func configuredServer(_ defaults: UserDefaults = .standard) -> String {
    guard let stored = defaults.string(forKey: "server") else { return defaultServerAddress }
    if let valid = validatedServerAddress(stored) { return valid }
    defaults.removeObject(forKey: "server")
    return defaultServerAddress
}
