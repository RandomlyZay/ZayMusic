import SwiftUI

/// A form button that shows the spinner for its own request and can't be tapped twice.
struct PendingButton: View {
    let title: String
    var role: ButtonRole? = nil
    var pending = false
    var enabled = true
    var identifier = ""
    let action: () -> Void

    var body: some View {
        Button(role: role, action: action) {
            HStack(spacing: 8) {
                Text(title)
                if pending { ProgressView().controlSize(.small) }
            }
        }
        .disabled(pending || !enabled)
        .accessibilityValue(pending ? "In progress" : "")
        .accessibilityIdentifier(identifier)
    }
}

/// One setting's result, shown in its own section instead of at the top of the form.
struct SettingsResult: Equatable {
    var text: String
    var failed: Bool
}

struct SettingsFeedback: View {
    let result: SettingsResult
    var identifier = ""

    var body: some View {
        Label(result.text, systemImage: result.failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
            .font(.footnote)
            .foregroundStyle(result.failed ? .orange : Theme.accent)
            .accessibilityIdentifier(identifier)
    }
}

/// The connection status both settings pages read: loaded on appear and on pull to refresh,
/// never polled. The server's own values are kept as plain JSON like everywhere else.
@MainActor final class ConnectionStatusModel: ObservableObject {
    @Published private(set) var value: [String: Any] = [:]
    @Published private(set) var unavailable = false

    var youtube: [String: Any] { value["youtube"] as? [String: Any] ?? [:] }
    var oauth: [String: Any] { youtube["oauth"] as? [String: Any] ?? [:] }
    var flow: [String: Any] { value["oauthFlow"] as? [String: Any] ?? [:] }
    var oauthError: String { value["oauthError"] as? String ?? "" }
    var signingIn: Bool { !(flow["user_code"] as? String ?? "").isEmpty }

    func refresh(_ core: NativeCore?) async {
        guard let core else {
            unavailable = true
            return
        }
        do {
            let text = try await Task.detached { try core.managementStatus() }.value
            value = decodeJSON(text)
            unavailable = false
        } catch {
            // The last known status stays on screen behind the "connection lost" banner.
            unavailable = true
        }
    }
}

/// The YouTube Music session in plain words; unknown values pass through.
func youtubeSessionState(_ youtube: [String: Any]) -> String {
    guard youtube["configured"] as? Bool == true else { return "Not connected" }
    guard youtube["verified"] as? Bool == true else { return "Needs attention" }
    return youtube["premium"] as? Bool == true ? "Connected · Premium" : "Connected"
}

/// The server's managed-browser states in plain words; unknown values pass through.
func youtubeBrowserState(_ youtube: [String: Any]) -> String {
    switch youtube["browser"] as? String {
    case nil, "": return "Not set up"
    case "connected": return "Signed in"
    case "signed_out": return "Signed out"
    case "disconnected": return "Offline"
    case let other?: return other
    }
}

func youtubeBrowserHelp(_ youtube: [String: Any]) -> String {
    switch youtube["browser"] as? String {
    case "signed_out": return "Open the remote browser and sign in to YouTube Music once."
    case "disconnected": return "The server's managed browser isn't running. Check the server."
    default: return ""
    }
}

func youtubeReloginState(_ youtube: [String: Any]) -> String? {
    guard let state = youtube["lastReloginState"] as? String, !state.isEmpty else { return nil }
    switch state {
    case "reconnected": return "Reconnected automatically"
    case "needs_human": return "Needs you to sign in"
    case "busy": return "In progress"
    case "failed": return "Failed"
    case "disabled": return "Off"
    default: return state.replacingOccurrences(of: "_", with: " ").capitalized
    }
}
