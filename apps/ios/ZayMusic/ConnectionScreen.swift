import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Stock iOS settings form over the shared core's server and YouTube session contracts.
struct ConnectionScreen: View {
    @EnvironmentObject var music: Music
    @AppStorage("server") private var storedServer = defaultServerAddress
    @State private var server = ""
    @State private var remote = ""
    @State private var status: [String: Any] = [:]
    @State private var statusUnavailable = false
    @State private var cookieText = ""
    @State private var busy = false
    @State private var confirmDisconnect = false
    @State private var choosingCookieFile = false
    @State private var loaded = false
    @FocusState private var focus: Field?
    private enum Field { case server, remote, cookies }

    private var preferences: [String: Any] { status["preferences"] as? [String: Any] ?? [:] }
    private var youtube: [String: Any] { status["youtube"] as? [String: Any] ?? [:] }
    private var oauth: [String: Any] { youtube["oauth"] as? [String: Any] ?? [:] }
    private var flow: [String: Any] { status["oauthFlow"] as? [String: Any] ?? [:] }
    private var savedRemote: URL? {
        (preferences["remoteBrowserUrl"] as? String).flatMap { validatedServerAddress($0) }.flatMap { URL(string: $0) }
    }
    private var oauthError: String { status["oauthError"] as? String ?? "" }
    private var sessionState: String {
        guard youtube["configured"] as? Bool == true else { return "Not connected" }
        guard youtube["verified"] as? Bool == true else { return "Needs attention" }
        return youtube["premium"] as? Bool == true ? "Connected · Premium" : "Connected"
    }
    /// The server's managed-browser states in plain words; unknown values pass through.
    private var browserState: String {
        switch youtube["browser"] as? String {
        case nil, "": return "Not set up"
        case "connected": return "Signed in"
        case "signed_out": return "Signed out"
        case "disconnected": return "Offline"
        case let other?: return other
        }
    }
    private var browserHelp: String {
        switch youtube["browser"] as? String {
        case "signed_out": return "Open the remote browser and sign in to YouTube Music once."
        case "disconnected": return "The server's managed browser isn't running. Check the server."
        default: return ""
        }
    }
    private var reloginState: String? {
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

    var body: some View {
        Form {
            serverSection
            youtubeSection
            oauthSection
            cookiesSection
        }
        .navigationTitle("Connection")
        .scrollDismissesKeyboard(.interactively)
        // Return inserts a line in the multiline cookie editor, so the keyboard needs Done.
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { focus = nil }
            }
        }
        .confirmationDialog("Disconnect YouTube cookies?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { perform(["op": "disconnectCookies"], success: "Cookies disconnected.") }
        } message: { Text("Acquisitions that need YouTube Music sign-in stop until you reconnect.") }
        .task {
            if !loaded {
                server = storedServer
                if let core = music.core { remote = decodeJSON((try? core.preferences()) ?? "{}")["remoteBrowserUrl"] as? String ?? "" }
                loaded = true
            }
            // Status refreshes also advance an OAuth device flow; the core rate-limits its polls.
            while !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { break }
            }
        }
        .onDisappear { cookieText = "" }
        .fileImporter(isPresented: $choosingCookieFile, allowedContentTypes: [.plainText, .text, .data]) { result in
            // The file is read once into the form; it is never copied, logged or kept.
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 1_000_000,
                  let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8), !text.isEmpty else {
                music.toasts.show("Choose a cookies.txt file exported from your browser.", style: .error)
                return
            }
            cookieText = text
            music.toasts.show("Cookie file loaded. Tap Connect YouTube Music to send it.", style: .info)
        }
    }
    private var serverSection: AnyView {
        AnyView(
            Section {
                TextField("Server address", text: $server, prompt: Text(defaultServerAddress))
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focus, equals: .server)
                    .accessibilityIdentifier("server-address")
                if let current = preferences["server"] as? String, !current.isEmpty {
                    LabeledContent("Connected to", value: current)
                }
                Button("Save server address") { saveServer() }
                    .disabled(server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } header: { Text("Server") } footer: { Text("Use the server's Tailscale HTTPS address. Restart ZayMusic after changing servers.") }
        )
    }

    private var youtubeSection: AnyView {
        AnyView(
            Section {
                if statusUnavailable && status.isEmpty {
                    Label("Connection status unavailable. Check Tailscale.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                } else if status.isEmpty {
                    HStack(spacing: 10) { ProgressView(); Text("Checking connection…").foregroundStyle(.secondary) }
                } else {
                    LabeledContent("Managed browser", value: browserState)
                        .accessibilityElement(children: .combine)
                        .accessibilityValue(browserState)
                        .accessibilityIdentifier("managed-browser-status")
                    if !browserHelp.isEmpty { Text(browserHelp).font(.footnote).foregroundStyle(.secondary) }
                    LabeledContent("Session", value: sessionState).accessibilityIdentifier("youtube-session")
                    if youtube["selfRelogin"] as? Bool == true {
                        Text("The server reconnects the managed session automatically.").font(.footnote).foregroundStyle(.secondary)
                    }
                    if let state = reloginState { LabeledContent("Last reconnect", value: state) }
                    if let days = (youtube["expiresInDays"] as? NSNumber)?.intValue {
                        LabeledContent("Cookies expire", value: days <= 0 ? "Expired" : "In \(days) day\(days == 1 ? "" : "s")")
                    }
                    if let text = youtube["message"] as? String, !text.isEmpty { Text(text).font(.footnote) }
                }
                TextField("Remote browser URL", text: $remote, prompt: Text("https://server:8446/vnc.html"))
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focus, equals: .remote)
                    .accessibilityIdentifier("remote-browser-url")
                Button("Save browser address") { saveRemote() }
                    .disabled(remote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if let url = savedRemote {
                    Link(destination: url) { Label("Open remote browser", systemImage: "safari") }
                }
                Button("Verify connection") { perform(["op": "verifyConnection"], success: "Connection checked.") }
                if youtube["configured"] as? Bool == true {
                    Button("Disconnect cookies", role: .destructive) { confirmDisconnect = true }
                }
            } header: { Text("YouTube Music") } footer: { Text("Sign in once in the server's managed browser. ZayMusic never stores YouTube credentials.") }
            .disabled(busy)
        )
    }

    private var oauthSection: AnyView {
        AnyView(
            Section {
                LabeledContent("API connection", value: oauth["connected"] as? Bool == true ? "Connected" : "Disconnected")
                    .accessibilityIdentifier("oauth-state")
                if let code = flow["user_code"] as? String, !code.isEmpty {
                    Text(code).font(.title2.monospaced().weight(.semibold)).textSelection(.enabled)
                        .accessibilityLabel("Authorization code \(code)")
                        .accessibilityIdentifier("oauth-code")
                    if let text = flow["verification_url"] as? String, let url = URL(string: text) {
                        Link(destination: url) { Label("Authorize in browser", systemImage: "safari") }
                    }
                    Button { UIPasteboard.general.string = code; music.toasts.show("Code copied.", style: .info) } label: { Label("Copy code", systemImage: "doc.on.doc") }
                    HStack(spacing: 10) { ProgressView(); Text("Waiting for authorization…").foregroundStyle(.secondary) }
                    Button("Get a new code") { perform(["op": "oauthStart"], success: "New code ready.") }
                    // Cancelling forgets the pending code only; an existing connection is kept.
                    Button("Cancel sign-in", role: .cancel) { perform(["op": "oauthCancel"], success: "Sign-in cancelled.") }
                        .accessibilityIdentifier("oauth-cancel")
                } else if oauth["connected"] as? Bool == true {
                    Button("Disconnect Google API", role: .destructive) { perform(["op": "oauthDisconnect"], success: "Google API disconnected.") }
                } else {
                    Button("Connect Google API") { perform(["op": "oauthStart"], success: "Enter the code to authorize ZayMusic.") }
                        .disabled(oauth["configured"] as? Bool != true)
                    if oauth["configured"] as? Bool != true {
                        Text("Configure the OAuth client on the server first.").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if !oauthError.isEmpty {
                    Label(oauthError, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.orange)
                        .accessibilityIdentifier("oauth-error")
                }
            } header: { Text("Google API (OAuth)") } footer: { Text("Sign-in codes stay in memory and expire automatically.") }
            .disabled(busy)
        )
    }

    private var cookiesSection: AnyView {
        AnyView(
            Section {
                DisclosureGroup("Paste cookies.txt contents") {
                    TextEditor(text: $cookieText)
                        .font(.footnote.monospaced())
                        .frame(minHeight: 140)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.asciiCapable)
                        .privacySensitive()
                        .focused($focus, equals: .cookies)
                        .accessibilityLabel("Cookies.txt contents")
                        .accessibilityIdentifier("cookie-input")
                    PasteButton(payloadType: String.self) { values in
                        let text = values.joined(separator: "\n")
                        Task { @MainActor in cookieText = text }
                    }
                }
                Button { choosingCookieFile = true } label: { Label("Choose cookies.txt file", systemImage: "doc") }
                    .accessibilityIdentifier("cookie-file")
                Button("Connect YouTube Music") { sendCookies() }
                    .disabled(cookieText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if !cookieText.isEmpty {
                    Button("Clear pasted cookies", role: .destructive) { cookieText = "" }
                }
            } header: { Text("Advanced — manual cookies") } footer: { Text("Managed sign-in is preferred. Cookies are sent to the server once and never saved in this app.") }
            .disabled(busy)
        )
    }

    func refresh() async {
        guard let core = music.core else { statusUnavailable = true; return }
        do {
            status = decodeJSON(try await Task.detached { try core.managementStatus() }.value)
            statusUnavailable = false
        } catch { statusUnavailable = true }
    }
    func saveServer() {
        // Never persist an address carrying credentials; the core enforces the same rule.
        guard let address = validatedServerAddress(server) else { music.toasts.show("Use an HTTP(S) URL without credentials.", style: .error); return }
        do {
            guard let core = music.core else { throw CocoaError(.fileNoSuchFile) }
            try core.setPreference(key: "server", value: address)
            storedServer = address
            server = address
            music.toasts.show("Saved. Restart ZayMusic to connect to the new server.", style: .success)
        } catch { music.toasts.show("Address could not be saved.", style: .error) }
    }
    func saveRemote() {
        guard let address = validatedServerAddress(remote) else { music.toasts.show("Use an HTTP(S) URL without credentials, query or fragment.", style: .error); return }
        do {
            guard let core = music.core else { throw CocoaError(.fileNoSuchFile) }
            try core.setPreference(key: "remoteBrowserUrl", value: address)
            remote = address
            music.toasts.show("Browser address saved.", style: .success)
            Task { await refresh() }
        } catch { music.toasts.show("Browser address could not be saved.", style: .error) }
    }
    func sendCookies() {
        focus = nil
        let cookies = cookieText
        busy = true
        Task {
            let ok = await music.manage(["op": "saveCookies", "cookies": cookies])
            if ok { cookieText = "" }
            await refresh()
            busy = false
            music.toasts.show(ok ? "Cookies sent. Verify the connection to confirm." : "Cookies were not accepted. Check the contents and retry.", style: ok ? .info : .error)
        }
    }
    func perform(_ command: [String: Any], success: String) {
        busy = true
        Task {
            let ok = await music.manage(command)
            await refresh()
            busy = false
            music.toasts.show(ok ? success : "Action failed. Check the connection and retry.", style: ok ? .success : .error)
        }
    }
}
