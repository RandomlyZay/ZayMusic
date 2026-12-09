import Foundation

/// How sure the app is about the server. Never carries an address, account data or a raw error.
enum ConnectionLevel: Equatable {
    case checking
    case connected
    case attention
    case unreachable
}

struct ConnectionStatus: Equatable {
    var level: ConnectionLevel
    var text: String

    init(level: ConnectionLevel = .checking, text: String = "Checking…") {
        self.level = level
        self.text = text
    }

    /// A warning icon in Settings; "checking" is not a problem yet.
    var attention: Bool { level == .attention || level == .unreachable }
}

/// The Settings connection row's one line, from a reachability probe and the server's YouTube state.
func connectionStatus(reachable: Bool, youtube: [String: Any]) -> ConnectionStatus {
    guard reachable else { return ConnectionStatus(level: .unreachable, text: "Can't reach server") }
    if youtube["configured"] as? Bool != true { return ConnectionStatus(level: .attention, text: "YouTube Music not connected") }
    if youtube["verified"] as? Bool != true { return ConnectionStatus(level: .attention, text: "YouTube Music needs attention") }
    return ConnectionStatus(level: .connected, text: "Connected")
}

/// What the Connect button found on the address the person typed.
enum ServerConnectOutcome: Equatable {
    case connected(imports: Bool)
    case alreadyConnected
    case invalidAddress
    case unreachable
    case unavailable

    var succeeded: Bool {
        switch self {
        case .connected, .alreadyConnected: return true
        case .invalidAddress, .unreachable, .unavailable: return false
        }
    }

    /// Plain words for the row under the button. The typed address is never echoed back.
    var message: String {
        switch self {
        case .connected(imports: true): return "Connected."
        case .connected(imports: false): return "Connected. Imports aren't available on this server."
        case .alreadyConnected: return "Already connected to this server."
        case .invalidAddress: return "Use an HTTP(S) address without a username or password."
        case .unreachable: return "Couldn't reach this server. Check the address and your network."
        case .unavailable: return "Couldn't open this server's data on this iPhone."
        }
    }
}
