import Foundation
import MediaPlayer

/// A server that answered a probe, with the core that will talk to it.
struct ProbedServer {
    let server: String
    let core: NativeCore
    /// Whether the server's import service answered. Music works without it; imports do not.
    let imports: Bool
}

/// The directory one server keeps its catalog cache, queue and downloads in. The server that owns
/// the app's existing directory keeps it, so switching away and back never moves its data.
func nativeServerDirectory(for server: String, defaults: UserDefaults = .standard) -> URL {
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    return serverDataDirectory(root: support.appendingPathComponent("ZayMusic"), server: server, legacyOwner: serverLegacyOwner(defaults))
}

extension Music {
    /// The address the live core answers for. Used to prefill the field and to spot the same server.
    var currentServerAddress: String? {
        guard let core, let text = try? core.preferences() else { return nil }
        return (decodeJSON(text)["server"] as? String).flatMap(validatedServerAddress)
    }

    /// Validates and probes another server, then moves the app onto it without a restart.
    /// Nothing is torn down until the new address has answered, so a bad address changes nothing.
    func connect(to address: String) async -> ServerConnectOutcome {
        guard let server = validatedServerAddress(address) else { return .invalidAddress }
        if let current = currentServerAddress, serverOriginKey(current) == serverOriginKey(server) { return .alreadyConnected }
        switch await probe(server) {
        case .unreachable: return .unreachable
        case .unavailable: return .unavailable
        case .ready(let probed):
            await adopt(probed)
            return .connected(imports: probed.imports)
        }
    }

    private enum Probe {
        case ready(ProbedServer)
        case unreachable
        case unavailable
    }

    /// A new core in its own directory. The library's `ping` proves the server, the import
    /// service's health check (`/healthz` through the gateway) says whether imports work.
    private func probe(_ server: String) async -> Probe {
        let directory = nativeServerDirectory(for: server)
        return await Task.detached(priority: .userInitiated) { () -> Probe in
            guard let core = try? NativeCore(server: server, directory: directory.path) else { return .unavailable }
            guard (try? core.api(service: "rest", endpoint: "ping", method: "GET", parameters: "{}")) != nil else { return .unreachable }
            let imports = (try? core.api(service: "fetch", endpoint: "healthz", method: "GET", parameters: "{}")) != nil
            return .ready(ProbedServer(server: server, core: core, imports: imports))
        }.value
    }

    /// Stops playback, closes the old background session and hands the new core to everything that
    /// reads it. Everything cached from the old server goes with it.
    private func adopt(_ probed: ProbedServer) async {
        // A saved position stays on the old server; nothing from it is playable after this point.
        pause()
        player.pause()
        // A radio request in flight answers for the old server, so its result is dropped.
        radioTask?.cancel()
        radioTask = nil
        forgetItems()
        player.removeAllItems()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        core?.setObserver(observer: nil)
        let previous = downloads
        // Cleared before the session closes, so no download action can reach the old core.
        downloads = nil
        await previous?.shutdown()
        let fresh = BackgroundDownloads(core: probed.core)
        core = probed.core
        downloads = fresh
        NativeEnvironment.shared.core = probed.core
        NativeEnvironment.shared.downloads = fresh
        UserDefaults.standard.set(probed.server, forKey: "server")
        // A play started while the old session closed would still stream the old server.
        player.pause()
        forgetItems()
        player.removeAllItems()

        downloadStates.reset()
        artCache.removeAllObjects()
        playContext = [:]
        shuffleOn = false
        repeatMode = "off"
        playbackEpoch = 0
        playbackError = ""
        radioError = ""
        wantsPlayback = false
        resumeAfterRadio = false
        pendingResume = nil
        setCurrent(nil)
        // This server's own queue comes back paused, as it does at launch.
        autoplay = decodeJSON((try? probed.core.queueCommand(command: "{}")) ?? "{}")["autoplay"] as? Bool ?? true
        rebuild(start: false)
        await resetSavedVolume(for: probed.core)
        observeCore()
        downloadsChanged()
        refreshAttention()
        serverStatus = ConnectionStatus()
        changes.send(.server)
    }

    /// One reachability probe and one status read for the Settings connection row. Loading on
    /// appear and on pull to refresh is enough: nothing here is polled.
    func refreshServerStatus() async {
        guard let core else {
            serverStatus = connectionStatus(reachable: false, youtube: [:])
            return
        }
        let reachable = await Task.detached(priority: .utility) {
            (try? core.api(service: "rest", endpoint: "ping", method: "GET", parameters: "{}")) != nil
        }.value
        var youtube: [String: Any] = [:]
        if reachable, let text = await Task.detached(operation: { try? core.managementStatus() }).value {
            youtube = decodeJSON(text)["youtube"] as? [String: Any] ?? [:]
        }
        serverStatus = connectionStatus(reachable: reachable, youtube: youtube)
    }
}
