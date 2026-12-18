import Foundation

/// The commit/build string the app shows in Settings and puts in reports.
func appBuildString(in bundle: Bundle = .main) -> String {
    bundle.object(forInfoDictionaryKey: "ZayBuild") as? String ?? "local"
}

/// One in-memory native error saved for the next problem report.
struct ReportedError {
    let date: Date
    let type: String
    let message: String
    let stack: [String]
}

/// Bounded, process-lifetime error history. Requests are tracked by the core
/// beside the HTTP client; this buffer covers UI and native errors.
final class ReportLog: @unchecked Sendable {
    static let shared = ReportLog()
    static let errorLimit = 20

    private let lock = NSLock()
    private let limit: Int
    private var errors: [ReportedError] = []

    init(limit: Int = ReportLog.errorLimit) {
        self.limit = max(1, limit)
    }

    /// Adds an error, dropping the oldest entry once the ring is full.
    func recordError(_ message: String, type: String = "error",
                     stack: [String]? = nil, at date: Date = Date()) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let entry = ReportedError(date: date, type: type, message: trimmed,
                                  stack: stack ?? Thread.callStackSymbols)
        lock.lock()
        errors.append(entry)
        if errors.count > limit { errors.removeFirst(errors.count - limit) }
        lock.unlock()
    }

    func recordError(_ error: Error, type: String = "native",
                     stack: [String]? = nil, at date: Date = Date()) {
        recordError(error.localizedDescription, type: type, stack: stack, at: date)
    }

    /// Oldest to newest, ready for the report JSON.
    func snapshot() -> [[String: Any]] {
        lock.lock()
        let entries = errors
        lock.unlock()
        return entries.map { entry in
            [
                "timestamp": ReportBuilder.timestamp(entry.date),
                "type": entry.type,
                "message": entry.message,
                "stack": entry.stack,
            ]
        }
    }

    func reset() {
        lock.lock()
        errors.removeAll()
        lock.unlock()
    }
}

/// Async Send guard: one POST per sheet presentation, and late replies after
/// the sheet closed are ignored. Failed sends may be retried.
final class ReportSendGate {
    enum Phase: Equatable {
        case idle, sending, sent, failed
    }

    private(set) var phase: Phase = .idle
    private(set) var closed = false

    /// Returns false for a second tap while sending, after success, or after close.
    func begin() -> Bool {
        guard !closed, phase == .idle || phase == .failed else { return false }
        phase = .sending
        return true
    }

    func close() {
        closed = true
    }

    /// Applies a reply only while this presentation is still open and sending.
    @discardableResult
    func receive(success: Bool) -> Phase? {
        guard !closed, phase == .sending else { return nil }
        phase = success ? .sent : .failed
        return phase
    }
}

/// Pure report payload helpers shared by the sheet, native tests and the app.
enum ReportBuilder {
    static let appName = "ZayMusic"

    /// ISO-8601 with milliseconds and the client's explicit UTC offset.
    static func timestamp(_ date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let interval = date.timeIntervalSince1970
        let whole = floor(interval)
        let millis = max(0, min(999, Int((interval - whole) * 1000)))
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second],
                                            from: Date(timeIntervalSince1970: whole))
        let offset = timeZone.secondsFromGMT(for: date)
        let sign = offset >= 0 ? "+" : "-"
        let magnitude = abs(offset)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02d.%03d%@%02d:%02d",
                      parts.year ?? 0, parts.month ?? 0, parts.day ?? 0,
                      parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0,
                      millis, sign, magnitude / 3600, (magnitude % 3600) / 60)
    }

    static func screenshotDataURL(_ png: Data) -> String {
        "data:image/png;base64,\(png.base64EncodedString())"
    }

    static func makeReport(id: String,
                           createdAt: Date = Date(),
                           timeZone: TimeZone = .current,
                           app: String = "ZayMusic",
                           build: String,
                           platform: String,
                           userAgent: String,
                           viewport: [String: Any],
                           devicePixelRatio: Double,
                           screen: String,
                           uiState: [String: Any],
                           note: String,
                           errors: [[String: Any]],
                           requests: [[String: Any]],
                           screenshotPNG: Data?) -> [String: Any] {
        [
            "id": id,
            "created_at": timestamp(createdAt, timeZone: timeZone),
            "app": app,
            "build": build,
            "platform": platform,
            "user_agent": userAgent,
            "viewport": viewport,
            "device_pixel_ratio": devicePixelRatio,
            "screen": screen,
            "ui_state": uiState,
            "note": note,
            "recent_errors": errors,
            "recent_requests": requests,
            "screenshot": screenshotPNG.map(screenshotDataURL) ?? NSNull(),
        ]
    }

    static func sendBody(_ report: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
    }

    /// `POST /api/agent-reports` on the app's configured server.
    static func endpointURL(server: String) -> URL? {
        let trimmed = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: trimmed),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil else { return nil }
        let base = parts.path.hasSuffix("/") ? String(parts.path.dropLast()) : parts.path
        parts.path = base + "/api/agent-reports"
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }
}
