import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Everything in the connection settings that most people never open: the Google API sign-in,
/// manual cookies and the server's remote browser.
struct ConnectionAdvancedScreen: View {
    @EnvironmentObject private var music: Music
    @StateObject private var connection = ConnectionStatusModel()
    @State private var remote = ""
    @State private var cookieText = ""
    @State private var pending: String?
    @State private var feedback: [String: SettingsResult] = [:]
    @State private var choosingCookieFile = false
    @State private var loaded = false
    @FocusState private var focus: Field?

    private enum Field { case remote, cookies }

    private var savedRemote: URL? {
        validatedServerAddress(remote).flatMap { URL(string: $0) }
    }

    var body: some View {
        Form {
            // Boxed so the form does not become one very large type on the main thread's small stack.
            AnyView(browserSection)
            AnyView(oauthSection)
            AnyView(cookiesSection)
        }
        .navigationTitle("Advanced")
        .scrollDismissesKeyboard(.interactively)
        .refreshable { await refresh() }
        .task { await load() }
        .task(id: connection.signingIn) { await pollWhileSigningIn() }
        // Return inserts a line in the multiline cookie editor, so the keyboard needs Done.
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { focus = nil }
            }
        }
        .fileImporter(isPresented: $choosingCookieFile, allowedContentTypes: [.plainText, .text, .data]) { result in
            // The file is read once into the form; it is never copied, logged or kept.
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 1_000_000,
                  let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8), !text.isEmpty else {
                feedback["cookies"] = SettingsResult(text: "Choose a cookies.txt file exported from your browser.", failed: true)
                return
            }
            cookieText = text
            feedback["cookies"] = SettingsResult(text: "Cookie file loaded. Tap Connect YouTube Music to send it.", failed: false)
        }
        .onDisappear { cookieText = "" }
    }

    @ViewBuilder private var browserSection: some View {
        Section {
            TextField("Remote browser URL", text: $remote, prompt: Text("https://server:8446/vnc.html"))
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focus, equals: .remote)
                .accessibilityIdentifier("remote-browser-url")
            PendingButton(title: "Save browser address", pending: pending == "remote", enabled: pending == nil && !trimmedRemote.isEmpty) {
                saveRemote()
            }
            if let url = savedRemote {
                Link(destination: url) { Label("Open remote browser", systemImage: "safari") }
            }
            result("browser", identifier: "browser-result")
        } header: {
            Text("Remote browser")
        } footer: {
            Text("The server's browser page for signing in to YouTube Music.")
        }
    }

    @ViewBuilder private var oauthSection: some View {
        Section {
            LabeledContent("API connection", value: connection.oauth["connected"] as? Bool == true ? "Connected" : "Disconnected")
                .accessibilityIdentifier("oauth-state")
            if let code = connection.flow["user_code"] as? String, !code.isEmpty {
                Text(code).font(.title2.monospaced().weight(.semibold)).textSelection(.enabled)
                    .accessibilityLabel("Authorization code \(code)")
                    .accessibilityIdentifier("oauth-code")
                if let text = connection.flow["verification_url"] as? String, let url = URL(string: text) {
                    Link(destination: url) { Label("Authorize in browser", systemImage: "safari") }
                }
                Button {
                    UIPasteboard.general.string = code
                    feedback["oauth"] = SettingsResult(text: "Code copied.", failed: false)
                } label: {
                    Label("Copy code", systemImage: "doc.on.doc")
                }
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Waiting for authorization…").foregroundStyle(.secondary)
                }
                PendingButton(title: "Get a new code", pending: pending == "oauthStart", enabled: pending == nil) {
                    perform("oauthStart", "oauth", ["op": "oauthStart"], success: "New code ready.")
                }
                // Cancelling forgets the pending code only; an existing connection is kept.
                PendingButton(title: "Cancel sign-in", role: .cancel, pending: pending == "oauthCancel",
                              enabled: pending == nil, identifier: "oauth-cancel") {
                    perform("oauthCancel", "oauth", ["op": "oauthCancel"], success: "Sign-in cancelled.")
                }
            } else if connection.oauth["connected"] as? Bool == true {
                PendingButton(title: "Disconnect Google API", role: .destructive, pending: pending == "oauthDisconnect", enabled: pending == nil) {
                    perform("oauthDisconnect", "oauth", ["op": "oauthDisconnect"], success: "Google API disconnected.")
                }
            } else {
                PendingButton(title: "Connect Google API", pending: pending == "oauthStart",
                              enabled: pending == nil && connection.oauth["configured"] as? Bool == true) {
                    perform("oauthStart", "oauth", ["op": "oauthStart"], success: "Enter the code to authorize ZayMusic.")
                }
                if connection.oauth["configured"] as? Bool != true {
                    Text("Configure the OAuth client on the server first.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            if !connection.oauthError.isEmpty {
                Label(connection.oauthError, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("oauth-error")
            }
            result("oauth", identifier: "oauth-result")
        } header: {
            Text("Google API")
        } footer: {
            Text("Used for YouTube search and imports. Sign-in codes stay in memory and expire automatically.")
        }
    }

    private var cookiesSection: some View {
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
            Button { choosingCookieFile = true } label: {
                Label("Choose cookies.txt file", systemImage: "doc")
            }
            .accessibilityIdentifier("cookie-file")
            PendingButton(title: "Connect YouTube Music", pending: pending == "cookies",
                          enabled: pending == nil && !trimmedCookies.isEmpty) {
                sendCookies()
            }
            if !cookieText.isEmpty {
                Button("Clear pasted cookies", role: .destructive) { cookieText = "" }
            }
            result("cookies", identifier: "cookies-result")
        } header: {
            Text("Manual cookies")
        } footer: {
            Text("Managed sign-in is preferred. Cookies are sent to the server once and never saved in this app.")
        }
    }

    @ViewBuilder private func result(_ section: String, identifier: String) -> some View {
        if let result = feedback[section] {
            SettingsFeedback(result: result, identifier: identifier)
        }
    }

    private var trimmedRemote: String { remote.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedCookies: String { cookieText.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func load() async {
        if !loaded {
            remote = currentRemoteBrowser()
            loaded = true
        }
        await refresh()
    }

    private func currentRemoteBrowser() -> String {
        guard let core = music.core, let text = try? core.preferences() else { return "" }
        return decodeJSON(text)["remoteBrowserUrl"] as? String ?? ""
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

    private func saveRemote() {
        guard let address = validatedServerAddress(trimmedRemote) else {
            feedback["browser"] = SettingsResult(text: "Use an HTTP(S) URL without credentials, query or fragment.", failed: true)
            return
        }
        guard pending == nil else { return }
        pending = "remote"
        feedback["browser"] = nil
        Task {
            var ok = false
            if let core = music.core {
                ok = await Task.detached { () -> Bool in
                    do { try core.setPreference(key: "remoteBrowserUrl", value: address); return true }
                    catch { return false }
                }.value
            }
            if ok { remote = address }
            feedback["browser"] = SettingsResult(text: ok ? "Browser address saved." : "Browser address could not be saved.",
                                                 failed: !ok)
            pending = nil
        }
    }

    private func sendCookies() {
        focus = nil
        guard pending == nil else { return }
        pending = "cookies"
        feedback["cookies"] = nil
        Task {
            let ok = await music.manage(["op": "saveCookies", "cookies": cookieText])
            if ok { cookieText = "" }
            await refresh()
            pending = nil
            feedback["cookies"] = SettingsResult(text: ok ? "Cookies sent. Verify the connection to confirm."
                                                         : "Cookies were not accepted. Check the contents and retry.",
                                                 failed: !ok)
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
            feedback[section] = SettingsResult(text: ok ? success : "That didn't work. Check the connection and try again.",
                                               failed: !ok)
        }
    }
}
