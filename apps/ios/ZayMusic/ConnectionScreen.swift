import SwiftUI
import UIKit

struct ConnectionScreen: View {
    @EnvironmentObject private var music: Music
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var connection = ConnectionStatusModel()
    @State private var pending: String?
    @State private var failed = false

    var body: some View {
        Form {
            Section {
                AnyView(status)
            }
            Section {
                NavigationLink(value: Route.connectionAdvanced) {
                    Label("Advanced", systemImage: "slider.horizontal.3").foregroundStyle(.primary)
                }
            }
        }
        .navigationTitle("YouTube Music")
        .refreshable { await refresh() }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await refresh()
        }
        .task(id: connection.signingIn && scenePhase == .active) {
            while connection.signingIn && scenePhase == .active && !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                await refresh()
            }
        }
    }

    @ViewBuilder private var status: some View {
        if connection.unavailable {
            Label("Can’t reach the server", systemImage: "wifi.slash")
            Button("Retry") { Task { await refresh() } }
                .accessibilityIdentifier("connection-retry")
        } else if connection.value.isEmpty {
            ProgressView("Checking connection…")
        } else if connection.connected {
            Label("Connected", systemImage: "checkmark.circle.fill")
                .foregroundStyle(Theme.accent)
                .accessibilityIdentifier("youtube-session")
            NavigationLink(value: Route.youtubePlaylists) {
                Label("Import a playlist", systemImage: "square.and.arrow.down")
            }.accessibilityIdentifier("import-youtube-playlist")
        } else {
            if connection.signingIn {
                AnyView(authorization)
            } else if connection.oauth["configured"] as? Bool == true {
                PendingButton(title: "Sign in with Google", pending: pending != nil, identifier: "google-sign-in") {
                    perform("oauthStart")
                }
            } else {
                Text("YouTube Music isn’t connected. Browser access is available in Advanced.")
                    .foregroundStyle(.secondary)
            }
            if failed || !connection.oauthError.isEmpty {
                Text(failed ? "Couldn’t update sign-in. Try again." : connection.oauthError)
                    .font(.footnote).foregroundStyle(.orange)
                    .accessibilityIdentifier("oauth-error")
            }
        }
    }

    @ViewBuilder private var authorization: some View {
        if let code = connection.flow["user_code"] as? String {
            Text("Enter this code on Google’s sign-in page.").font(.subheadline)
            Text(code).font(.title2.monospaced().weight(.semibold))
                .textSelection(.enabled).privacySensitive()
                .accessibilityIdentifier("oauth-code")
            if let text = connection.flow["verification_url"] as? String, let url = URL(string: text) {
                Button {
                    UIPasteboard.general.setItems([["public.utf8-plain-text": code]], options: [
                        .localOnly: true, .expirationDate: Date().addingTimeInterval(300)
                    ])
                    UIApplication.shared.open(url)
                } label: {
                    Label("Copy code and open Google", systemImage: "safari")
                }
            }
            ProgressView("Waiting for authorization…")
            PendingButton(title: "Cancel sign-in", role: .cancel, pending: pending != nil, identifier: "oauth-cancel") {
                perform("oauthCancel")
            }
        }
    }

    private func refresh() async {
        await connection.refresh(music.core)
        music.serverStatus = connectionStatus(reachable: !connection.unavailable, youtube: connection.youtube)
    }

    private func perform(_ operation: String) {
        guard pending == nil else { return }
        pending = operation
        failed = false
        Task {
            failed = !(await music.manage(["op": operation]))
            await refresh()
            pending = nil
        }
    }
}
