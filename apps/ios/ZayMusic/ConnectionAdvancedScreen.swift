import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Optional browser controls and explicit sign-out stay out of the normal import flow.
struct ConnectionAdvancedScreen: View {
    @EnvironmentObject private var music: Music
    @StateObject private var connection = ConnectionStatusModel()
    @State private var browser: URL?
    @State private var confirmSignOut = false
    @State private var confirmCookies = false
    @State private var cookieText = ""
    @State private var pending: String?
    @State private var feedback: [String: SettingsResult] = [:]
    @State private var choosingCookieFile = false
    @State private var checkingBrowser = true
    @FocusState private var focus: Field?

    private enum Field { case cookies }

    var body: some View {
        Form {
            // Boxed so the form does not become one very large type on the main thread's small stack.
            AnyView(browserSection)
            AnyView(sessionSection)
            AnyView(cookiesSection)
        }
        .navigationTitle("Advanced")
        .scrollDismissesKeyboard(.interactively)
        .refreshable { await load() }
        .task { await load() }
        .confirmationDialog("Sign out of Google?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) {
                perform("oauthDisconnect", "account", ["op": "oauthDisconnect"], success: "Signed out of Google.")
            }
        }
        .confirmationDialog("Remove browser cookies?", isPresented: $confirmCookies, titleVisibility: .visible) {
            Button("Remove cookies", role: .destructive) {
                perform("disconnect", "account", ["op": "disconnectCookies"], success: "Browser cookies removed.")
            }
        }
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
            LabeledContent("Managed browser", value: youtubeBrowserState(connection.youtube))
                .accessibilityElement(children: .combine)
                .accessibilityValue(youtubeBrowserState(connection.youtube))
                .accessibilityIdentifier("managed-browser-status")
            if let browser {
                Link(destination: browser) { Label("Open remote browser", systemImage: "safari") }
                    .accessibilityIdentifier("open-remote-browser")
            } else if checkingBrowser {
                ProgressView("Checking browser…")
            } else {
                Button("Browser unavailable. Retry") { Task { await loadBrowser() } }
            }
        } header: {
            Text("Remote browser")
        } footer: {
            Text("The server's browser page for signing in to YouTube Music.")
        }
    }

    private var sessionSection: some View {
        Section("Session controls") {
            if connection.youtube["configured"] as? Bool == true {
                PendingButton(title: "Verify cookies", pending: pending == "verify", enabled: pending == nil) {
                    perform("verify", "account", ["op": "verifyConnection"], success: "Cookies checked.")
                }
                PendingButton(title: "Remove cookies", role: .destructive, pending: pending == "disconnect", enabled: pending == nil) {
                    confirmCookies = true
                }
            }
            if connection.oauth["connected"] as? Bool == true {
                PendingButton(title: "Sign out of Google", role: .destructive, pending: pending == "oauthDisconnect", enabled: pending == nil) {
                    confirmSignOut = true
                }
            }
            result("account", identifier: "account-result")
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
            Text("Cookies are sent to the server once and never saved in this app.")
        }
    }

    @ViewBuilder private func result(_ section: String, identifier: String) -> some View {
        if let result = feedback[section] {
            SettingsFeedback(result: result, identifier: identifier)
        }
    }

    private var trimmedCookies: String { cookieText.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func load() async {
        async let browserCheck: Void = loadBrowser()
        await refresh()
        await browserCheck
    }

    @MainActor private func loadBrowser() async {
        checkingBrowser = true
        defer { checkingBrowser = false }
        guard !music.fixture, let url = URL(string: defaultServerAddress + "/api/native/config") else { return }
        do {
            let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
            let (data, response) = try await URLSession.shared.data(for: request)
            guard response.url == url, (response as? HTTPURLResponse)?.statusCode == 200,
                  let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                browser = nil
                return
            }
            browser = managedBrowserURL(value)
        } catch { browser = nil }
    }

    private func refresh() async {
        await connection.refresh(music.core)
        music.serverStatus = connectionStatus(reachable: !connection.unavailable, youtube: connection.youtube)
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
            feedback["cookies"] = SettingsResult(text: ok ? "Cookies sent."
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
