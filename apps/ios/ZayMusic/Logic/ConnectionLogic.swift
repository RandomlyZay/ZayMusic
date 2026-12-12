import Foundation

enum ConnectionLevel: Equatable {
    case checking, connected, disconnected, unreachable
}

struct ConnectionStatus: Equatable {
    var level: ConnectionLevel
    var text: String

    init(level: ConnectionLevel = .checking, text: String = "Checking…") {
        self.level = level
        self.text = text
    }

    var attention: Bool { level == .unreachable }
}

/// Playlist access can outlive the server browser session. Its cookie diagnostics stay in Advanced.
func hasYouTubeAccess(_ youtube: [String: Any]) -> Bool {
    let oauth = youtube["oauth"] as? [String: Any]
    return oauth?["connected"] as? Bool == true || youtube["verified"] as? Bool == true
}

func connectionStatus(reachable: Bool, youtube: [String: Any]) -> ConnectionStatus {
    guard reachable else { return ConnectionStatus(level: .unreachable, text: "Can't reach server") }
    guard !youtube.isEmpty else { return ConnectionStatus(level: .checking, text: "Status unavailable") }
    if hasYouTubeAccess(youtube) { return ConnectionStatus(level: .connected, text: "Connected") }
    return ConnectionStatus(level: .disconnected, text: "Not connected")
}
