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
        let originalOpus = version == currentVersion && value["format"] as? String == "opus"
        return DownloadTransferTag(id: id, ticket: ticket, version: version, originalOpus: originalOpus)
    }
}

enum DownloadTransferSource: Equatable {
    case rawDownload
    case legacyAAC
    case legacyMP4
    case other

    static func classify(_ url: URL?) -> DownloadTransferSource {
        guard let url else { return .other }
        if url.path == "/rest/download" || url.path.hasSuffix("/rest/download") { return .rawDownload }
        if url.deletingLastPathComponent().path.hasSuffix("/api/fetch/audio") { return .legacyAAC }
        if url.path.contains("/api/fetch/audio/") && url.lastPathComponent == "original.mp4" { return .legacyMP4 }
        return .other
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
    static let originalOpusMIMETypes: Set<String> = [
        "audio/ogg", "audio/opus", "application/octet-stream",
    ]

    static func normalizedSuffix(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    static func isOpusSong(_ song: [String: Any]) -> Bool {
        normalizedSuffix(song["suffix"] as? String) == "opus"
    }

    static func normalizedMIME(_ value: String?) -> String? {
        guard let value else { return nil }
        let base = value.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    static func restoreDecision(url: URL?, tag: DownloadTransferTag?, songSuffix: String?) -> DownloadTransferRestoreDecision {
        guard let url, let tag else { return .cancel }
        let source = DownloadTransferSource.classify(url)
        let suffix = normalizedSuffix(songSuffix)

        if tag.isCurrent {
            if source == .legacyAAC { return .cancel }
            if tag.originalOpus {
                guard source == .rawDownload else { return .cancel }
                return .keep(originalOpus: true)
            }
            return .keep(originalOpus: false)
        }

        // Tasks from earlier builds are untagged. Old AAC and MP4 tasks may hold
        // converted bytes; only keep an old MP4 transfer when its song is known
        // to be a non-Opus source that still uses that route.
        switch source {
        case .legacyAAC:
            return .cancel
        case .legacyMP4:
            guard let suffix, suffix != "opus" else { return .cancel }
            return .keep(originalOpus: false)
        case .rawDownload, .other:
            return .keep(originalOpus: suffix == "opus")
        }
    }

    static func completionDecision(
        url: URL?, tag: DownloadTransferTag?, songSuffix: String?,
        response: DownloadTransferHTTPResponse, actualBytes: Int64?
    ) -> DownloadTransferCompletionDecision {
        guard let url, let tag else { return .fail(reason: "interrupted") }
        let source = DownloadTransferSource.classify(url)
        let suffix = normalizedSuffix(songSuffix)
        let originalOpus: Bool

        if tag.isCurrent {
            originalOpus = tag.originalOpus
            if source == .legacyAAC { return .fail(reason: "interrupted") }
            if originalOpus && source != .rawDownload { return .fail(reason: "interrupted") }
        } else {
            originalOpus = suffix == "opus"
            switch source {
            case .legacyAAC:
                return .fail(reason: "interrupted")
            case .legacyMP4:
                guard let suffix, suffix != "opus" else { return .fail(reason: "interrupted") }
            case .rawDownload, .other:
                break
            }
        }

        if originalOpus {
            return originalOpusDecision(response: response, actualBytes: actualBytes)
        }
        return legacyDecision(response: response)
    }

    private static func originalOpusDecision(
        response: DownloadTransferHTTPResponse, actualBytes: Int64?
    ) -> DownloadTransferCompletionDecision {
        guard response.statusCode == 200 else { return .fail(reason: "http") }
        guard let mime = normalizedMIME(response.contentType), originalOpusMIMETypes.contains(mime) else {
            return .fail(reason: "http")
        }
        guard let actualBytes, actualBytes > 0 else { return .fail(reason: "http") }
        if let expected = response.expectedBytes, expected >= 0, expected != actualBytes {
            return .fail(reason: "http")
        }
        return .complete
    }

    private static func legacyDecision(response: DownloadTransferHTTPResponse) -> DownloadTransferCompletionDecision {
        guard let status = response.statusCode, (200...299).contains(status) else {
            return .fail(reason: "http")
        }
        let mime = normalizedMIME(response.contentType) ?? ""
        guard !mime.contains("json"), !mime.contains("text/html") else {
            return .fail(reason: "http")
        }
        return .complete
    }
}
