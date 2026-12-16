import Foundation

/// Versioned metadata stored on every new background download task. Tasks left by
/// earlier builds have no version tag, so their URL and song suffix decide whether
/// they are still safe to restore and commit.
struct DownloadTransferTag: Equatable {
    static let currentVersion = 2

    let id: String
    let ticket: UInt64
    let version: Int
    let originalOpus: Bool

    var isCurrent: Bool { version == Self.currentVersion }

    static func encode(id: String, ticket: UInt64, originalOpus: Bool) -> String {
        encodeJSON([
            "id": id, "ticket": ticket, "v": currentVersion,
            "format": originalOpus ? "opus" : "audio",
        ])
    }

    static func decode(_ description: String?) -> DownloadTransferTag? {
        guard let description else { return nil }
        let value = decodeJSON(description)
        guard let id = value["id"] as? String, !id.isEmpty, let ticket = value["ticket"] as? UInt64 else { return nil }
        let version = value["v"] as? Int ?? 1
        if version == 1 {
            return DownloadTransferTag(id: id, ticket: ticket, version: version, originalOpus: false)
        }
        guard version == currentVersion, let format = value["format"] as? String,
              format == "opus" || format == "audio" else { return nil }
        return DownloadTransferTag(id: id, ticket: ticket, version: version, originalOpus: format == "opus")
    }
}

enum DownloadTransferRestoreDecision: Equatable {
    case keep(originalOpus: Bool)
    case cancel
}

struct DownloadTransferHTTPResponse: Equatable {
    let statusCode: Int?
    let contentType: String?
    /// nil (or a negative value) means iOS did not report a usable expected length.
    let expectedBytes: Int64?
}

enum DownloadTransferCompletionDecision: Equatable {
    case complete
    case fail(reason: String)
}

/// Pure transfer rules shared by restoration and completion callbacks. A completion
/// can race restoration, so both paths make the same decision without shared state.
enum DownloadTransferPolicy {
    static func isOpusSong(_ song: [String: Any]) -> Bool {
        isOpusSuffix(song["suffix"] as? String)
    }

    private static func isOpusSuffix(_ suffix: String?) -> Bool {
        suffix?.lowercased().drop(while: { $0 == "." }) == "opus"
    }

    /// Both restore and a completion racing restore must enforce the same origin.
    static func belongsToServer(_ url: URL?, server: String) -> Bool {
        guard let url, var origin = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let expected = serverOriginKey(server) else { return false }
        origin.path = ""; origin.query = nil; origin.fragment = nil
        guard let address = origin.string else { return false }
        return serverOriginKey(address) == expected
    }

    static func restoreDecision(url: URL?, tag: DownloadTransferTag?, songSuffix: String?) -> DownloadTransferRestoreDecision {
        guard let url, let tag else { return .cancel }
        let opus = tag.isCurrent ? tag.originalOpus : isOpusSuffix(songSuffix)
        if url.path == "/rest/download" {
            let ids = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .filter { $0.name == "id" }.compactMap(\.value)
            return ids == [tag.id] ? .keep(originalOpus: opus) : .cancel
        }
        // Retire earlier AAC routes and old ALAC or MP4 tasks for Opus.
        // Other containers still need the server's original-quality MP4.
        guard !opus, tag.isCurrent || songSuffix != nil,
              url.path == "/api/fetch/audio/\(tag.id)/original.mp4" else { return .cancel }
        return .keep(originalOpus: false)
    }

    static func completionDecision(
        url: URL?, tag: DownloadTransferTag?, songSuffix: String?,
        response: DownloadTransferHTTPResponse, actualBytes: Int64?
    ) -> DownloadTransferCompletionDecision {
        guard case .keep(let originalOpus) = restoreDecision(url: url, tag: tag, songSuffix: songSuffix) else {
            return .fail(reason: "interrupted")
        }
        let mime = response.contentType?.components(separatedBy: ";").first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard let status = response.statusCode, (200...299).contains(status),
              !mime.contains("json"), !mime.contains("text/html") else { return .fail(reason: "http") }
        guard originalOpus else { return .complete }
        guard status == 200, ["audio/ogg", "audio/opus", "application/ogg", "application/octet-stream"].contains(mime),
              let actualBytes, actualBytes > 0 else { return .fail(reason: "http") }
        if let expected = response.expectedBytes, expected >= 0, expected != actualBytes {
            return .fail(reason: "http")
        }
        return .complete
    }
}
