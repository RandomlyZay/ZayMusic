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

@MainActor final class ConnectionStatusModel: ObservableObject {
    @Published private(set) var value: [String: Any] = [:]
    @Published private(set) var unavailable = false

    var youtube: [String: Any] { value["youtube"] as? [String: Any] ?? [:] }
    var oauth: [String: Any] { youtube["oauth"] as? [String: Any] ?? [:] }
    var flow: [String: Any] { value["oauthFlow"] as? [String: Any] ?? [:] }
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
