import SwiftUI
import UIKit

struct ConnectionScreen: View {
    @EnvironmentObject private var music: Music
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var connection = ConnectionStatusModel()
    @State private var confirmSignOut = false
    @State private var pending: String?
    @State private var retryTask: Task<Void, Never>?
    @State private var retryAttempt = 0
    @State private var retryGeneration = 0

    var body: some View {
        Form {
            Section {
                AnyView(status)
            }
            if connection.oauth["connected"] as? Bool == true {
                Section {
                    PendingButton(title: "Sign out of Google", role: .destructive, pending: pending != nil) {
                        confirmSignOut = true
                    }
                }
            }
        }
        .confirmationDialog("Sign out of Google?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) { perform("oauthDisconnect") }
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
                await refresh(resetRetry: false)
            }
        }
    }

    @ViewBuilder private var status: some View {
        if connection.unavailable {
            Label("You're offline", systemImage: "icloud.slash")
            Text("We’ll reconnect automatically when the server is reachable.")
                .font(.footnote).foregroundStyle(.secondary)
        } else if connection.value.isEmpty {
            ProgressView("Checking connection…")
        } else if connection.connected {
            Label("Connected", systemImage: "checkmark.circle.fill")
                .foregroundStyle(Theme.accent)
                .accessibilityIdentifier("youtube-session")
        } else {
            if connection.signingIn {
                AnyView(authorization)
            } else if connection.oauth["configured"] as? Bool == true {
                PendingButton(title: "Sign in with Google", pending: pending != nil, identifier: "google-sign-in") {
                    perform("oauthStart")
                }
            } else {
                Text("YouTube Music isn’t connected.")
                    .foregroundStyle(.secondary)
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
                    Label("Copy code and open Google", systemImage: "link")
                }
            }
            ProgressView("Waiting for authorization…")
            PendingButton(title: "Cancel sign-in", role: .cancel, pending: pending != nil, identifier: "oauth-cancel") {
                perform("oauthCancel")
            }
        }
    }

    private func refresh(resetRetry: Bool = true) async {
        if resetRetry {
            retryAttempt = 0
            retryTask?.cancel()
            retryTask = nil
        }
        retryGeneration += 1
        let generation = retryGeneration
        await connection.refresh(music.core)
        music.serverStatus = connectionStatus(reachable: !connection.unavailable, youtube: connection.youtube)
        // A newer refresh owns the state now; never schedule a retry for a stale reply.
        guard ReadRetryPolicy.isCurrent(request: generation, generation: retryGeneration,
                                        cancelled: Task.isCancelled) else { return }
        if connection.unavailable {
            scheduleRetry(generation: generation)
        } else {
            retryAttempt = 0
            retryTask?.cancel()
            retryTask = nil
        }
    }

    /// Silent bounded retry while the server is unreachable: pull-to-refresh and
    /// returning to the foreground restart the bound. The timer captures its
    /// generation, so a superseded attempt can never fire a stale refresh.
    private func scheduleRetry(generation: Int) {
        guard let delay = ReadRetryPolicy.delay(afterAttempt: retryAttempt + 1) else { return }
        retryAttempt += 1
        retryTask?.cancel()
        retryTask = Task {
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard ReadRetryPolicy.isCurrent(request: generation, generation: retryGeneration,
                                            cancelled: Task.isCancelled) else { return }
            await refresh(resetRetry: false)
        }
    }

    private func perform(_ operation: String) {
        guard pending == nil else { return }
        pending = operation
        Task {
            _ = await music.manage(["op": operation])
            await refresh()
            pending = nil
        }
    }
}
