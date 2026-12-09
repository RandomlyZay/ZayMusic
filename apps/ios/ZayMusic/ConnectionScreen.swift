import SwiftUI

/// The server this iPhone talks to, and the YouTube Music session it needs for imports.
/// The API sign-in, cookies and remote browser live one level deeper, under Advanced.
struct ConnectionScreen: View {
    @EnvironmentObject private var music: Music
    @EnvironmentObject private var router: Router
    @StateObject private var connection = ConnectionStatusModel()
    @State private var server = ""
    @State private var currentAddress = ""
    @State private var pending: String?
    @State private var feedback: [String: SettingsResult] = [:]
    @State private var confirmDisconnect = false
    @State private var loaded = false

    var body: some View {
        Form {
            // Boxed so the form does not become one very large type on the main thread's small stack.
            AnyView(bannerSection)
            AnyView(serverSection)
            AnyView(youtubeSection)
            AnyView(advancedSection)
        }
        .navigationTitle("Connection")
        .refreshable { await refresh() }
        .task { await load() }
        // Sign-in is the only thing worth waiting for: poll while a code is pending, then stop.
        .task(id: connection.signingIn) { await pollWhileSigningIn() }
        .confirmationDialog("Disconnect YouTube cookies?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) {
                perform("disconnect", "youtube", ["op": "disconnectCookies"], success: "Cookies disconnected.")
            }
        } message: {
            Text("Acquisitions that need YouTube Music sign-in stop until you reconnect.")
        }
    }

    @ViewBuilder private var bannerSection: some View {
        if connection.unavailable {
            Section {
                Label(connection.value.isEmpty
                      ? "Can't reach server. Check the address and your network."
                      : "Connection lost. Showing last known status",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
                Button("Retry") { Task { await refresh() } }
                    .accessibilityIdentifier("connection-retry")
            }
        }
    }

    @ViewBuilder private var serverSection: some View {
        Section {
            if !currentAddress.isEmpty {
                LabeledContent("Connected to", value: currentAddress)
                    .accessibilityIdentifier("current-server")
            }
            TextField("Server address", text: $server, prompt: Text(defaultServerAddress))
                .keyboardType(.URL)
                .textContentType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier("server-address")
            PendingButton(title: "Connect", pending: pending == "connect", enabled: pending == nil && !trimmedAddress.isEmpty,
                          identifier: "connect-server") {
                connectNow()
            }
            if let result = feedback["server"] {
                SettingsFeedback(result: result, identifier: "connect-result")
            }
        } header: {
            Text("Server")
        } footer: {
            Text("Connecting switches this iPhone in place. Each server keeps its own downloads and history.")
        }
    }

    @ViewBuilder private var youtubeSection: some View {
        Section {
            if connection.value.isEmpty {
                if connection.unavailable {
                    Text("Can't read the YouTube Music status.").foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Checking connection…").foregroundStyle(.secondary)
                    }
                }
            } else {
                LabeledContent("Session", value: youtubeSessionState(connection.youtube))
                    .accessibilityIdentifier("youtube-session")
                LabeledContent("Managed browser", value: youtubeBrowserState(connection.youtube))
                    .accessibilityElement(children: .combine)
                    .accessibilityValue(youtubeBrowserState(connection.youtube))
                    .accessibilityIdentifier("managed-browser-status")
                let help = youtubeBrowserHelp(connection.youtube)
                if !help.isEmpty { Text(help).font(.footnote).foregroundStyle(.secondary) }
                if connection.youtube["selfRelogin"] as? Bool == true {
                    Text("The server reconnects the managed session automatically.").font(.footnote).foregroundStyle(.secondary)
                }
                if let state = youtubeReloginState(connection.youtube) {
                    LabeledContent("Last reconnect", value: state)
                }
                if let days = (connection.youtube["expiresInDays"] as? NSNumber)?.intValue {
                    LabeledContent("Cookies expire", value: days <= 0 ? "Expired" : "In \(days) day\(days == 1 ? "" : "s")")
                }
                if let text = connection.youtube["message"] as? String, !text.isEmpty { Text(text).font(.footnote) }
            }
            PendingButton(title: "Verify connection", pending: pending == "verify", enabled: pending == nil) {
                perform("verify", "youtube", ["op": "verifyConnection"], success: "Connection checked.")
            }
            if connection.youtube["configured"] as? Bool == true {
                PendingButton(title: "Disconnect cookies", role: .destructive, pending: false, enabled: pending == nil) {
                    confirmDisconnect = true
                }
            }
            if let result = feedback["youtube"] {
                SettingsFeedback(result: result, identifier: "youtube-result")
            }
        } header: {
            Text("YouTube Music")
        } footer: {
            Text("Sign in once in the server's managed browser. ZayMusic never stores YouTube credentials on this iPhone.")
        }
    }

    private var advancedSection: some View {
        Section {
            NavigationLink(value: Route.connectionAdvanced) {
                Label("Advanced", systemImage: "slider.horizontal.3").foregroundStyle(.primary)
            }
        } footer: {
            Text("Google API sign-in, manual cookies and the remote browser.")
        }
    }

    private var trimmedAddress: String { server.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func load() async {
        if !loaded {
            currentAddress = music.currentServerAddress ?? ""
            server = currentAddress
            loaded = true
        }
        await refresh()
    }

    private func refresh() async {
        await connection.refresh(music.core)
        music.serverStatus = connectionStatus(reachable: !connection.unavailable, youtube: connection.youtube)
    }

    private func pollWhileSigningIn() async {
        guard connection.signingIn else { return }
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(4)) } catch { break }
            await refresh()
        }
    }

    private func connectNow() {
        guard pending == nil else { return }
        let typed = server
        pending = "connect"
        feedback["server"] = nil
        Task {
            let outcome = await music.connect(to: typed)
            pending = nil
            feedback["server"] = SettingsResult(text: outcome.message, failed: !outcome.succeeded)
            guard outcome.succeeded else { return }
            currentAddress = music.currentServerAddress ?? typed
            server = currentAddress
            router.serverChanged()
            await refresh()
        }
    }

    private func perform(_ id: String, _ section: String, _ command: [String: Any], success: String) {
        guard pending == nil else { return }
        pending = id
        feedback[section] = nil
        Task {
            let ok = await music.manage(command)
            await refresh()
            pending = nil
            feedback[section] = SettingsResult(text: ok ? success : "That didn't work. Check the connection and try again.", failed: !ok)
        }
    }
}
