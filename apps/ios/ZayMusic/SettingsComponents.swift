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
    var connected: Bool { hasYouTubeAccess(youtube) }
    var signingIn: Bool { !connected && !(flow["user_code"] as? String ?? "").isEmpty }
    private var request = 0

    func refresh(_ core: NativeCore?) async {
        request += 1
        let current = request
        guard let core else {
            unavailable = true
            return
        }
        do {
            let text = try await Task.detached { try core.managementStatus() }.value
            guard current == request else { return }
            value = decodeJSON(text)
            unavailable = false
        } catch {
            guard current == request else { return }
            // The last known status stays on screen behind the "connection lost" banner.
            unavailable = true
        }
    }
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
